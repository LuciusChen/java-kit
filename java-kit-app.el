;;; java-kit-app.el --- Spring Boot and Tomcat lifecycle tools  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Lucius Chen

;; This file is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This file is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this file.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; This module manages Spring Boot and Tomcat processes started by java-kit.
;; Processes are isolated by build-module root.  Stop and restart operations
;; never discover or signal unrelated JVMs.

;;; Code:

(require 'cl-lib)
(require 'compile)
(require 'seq)
(require 'subr-x)
(require 'java-kit)

(declare-function notifications-notify "notifications" (&rest parameters))

(defcustom java-kit-app-notifications t
  "Whether application lifecycle commands send desktop notifications."
  :type 'boolean
  :group 'java-kit)

(defcustom java-kit-app-auto-debug-attach t
  "Whether a debug service should invoke Dape after it becomes ready."
  :type 'boolean
  :group 'java-kit)

(defcustom java-kit-app-stop-timeout 10
  "Seconds a stopping service may take to exit before it is killed.

Stopping asks the process to terminate so that the application runs its
shutdown hooks.  Only a process still running after this time is killed."
  :type 'number
  :group 'java-kit)

(defcustom java-kit-spring-boot-port 8080
  "Expected Spring Boot HTTP port displayed in status messages.

This value does not override the application's own server configuration."
  :type 'natnum
  :group 'java-kit)

(defcustom java-kit-spring-boot-debug-port 5005
  "JDWP port used when starting Spring Boot in debug mode."
  :type 'natnum
  :group 'java-kit)

(defcustom java-kit-spring-boot-jvm-arguments nil
  "Additional JVM arguments used to start a Spring Boot JAR."
  :type '(repeat string)
  :group 'java-kit)

(defcustom java-kit-spring-boot-arguments nil
  "Application arguments appended when starting a Spring Boot JAR."
  :type '(repeat string)
  :group 'java-kit)

(defcustom java-kit-spring-boot-build-task nil
  "Build task and arguments used before starting Spring Boot.
Nil uses Maven `package -DskipTests' or Gradle `bootJar -x test'."
  :type '(choice (const :tag "Build-system default" nil) string)
  :group 'java-kit)

(defcustom java-kit-spring-boot-jar nil
  "Spring Boot JAR to run, relative to the module root or an absolute path.
Nil finds the newest runnable JAR in target or build/libs."
  :type '(choice (const :tag "Find built JAR" nil) file)
  :group 'java-kit)

(defcustom java-kit-tomcat-home #'java-kit-detect-tomcat-home
  "Tomcat installation used by deployment and lifecycle commands.

The value may be a directory or a function receiving the project context and
returning a directory.  The default detects `CATALINA_HOME', a `catalina.sh'
on PATH, or an unambiguous platform-standard installation."
  :type '(choice (const :tag "Auto-detect" java-kit-detect-tomcat-home)
                 (const :tag "Not configured" nil)
                 (directory :tag "Tomcat home")
                 (function :tag "Resolver function"))
  :group 'java-kit)

(defcustom java-kit-tomcat-java-home nil
  "Optional JDK home used to launch Tomcat.

The value may be nil, a directory, or a function receiving the project
context and returning a directory or nil.  Nil launches Tomcat with the
project JDK.  Set this separately when the Tomcat installation requires a
newer runtime than the application's compilation target."
  :type '(choice (const :tag "Use project JDK" nil)
                 (directory :tag "Tomcat JDK home")
                 (function :tag "Resolver function"))
  :group 'java-kit)

(defcustom java-kit-tomcat-instance-directory
  (expand-file-name "tomcat/"
                    (expand-file-name "java-kit/" user-emacs-directory))
  "Directory containing project-isolated Tomcat runtime instances."
  :type 'directory
  :group 'java-kit)

(defcustom java-kit-tomcat-base #'java-kit-tomcat-project-base
  "Tomcat runtime instance used by deployment and lifecycle commands.

The value may be nil, a directory, or a function receiving the project
context and returning a directory.  The default creates an isolated writable
runtime under `java-kit-tomcat-instance-directory'.  Nil uses `CATALINA_BASE'
when set and otherwise uses `java-kit-tomcat-home'."
  :type '(choice (const :tag "Project-isolated base"
                        java-kit-tomcat-project-base)
                 (const :tag "Environment or Tomcat home" nil)
                 (directory :tag "Tomcat base")
                 (function :tag "Resolver function"))
  :group 'java-kit)

(defcustom java-kit-tomcat-port 8080
  "Expected Tomcat HTTP port displayed in status messages."
  :type 'natnum
  :group 'java-kit)

(defcustom java-kit-tomcat-debug-port 8000
  "JDWP port used when starting Tomcat in debug mode."
  :type 'natnum
  :group 'java-kit)

(defcustom java-kit-tomcat-context-name nil
  "Optional deployed Tomcat context name without the `.war' suffix.

When nil, preserve the built WAR file name.  The value may also be a function
receiving the project context and returning a string or nil."
  :type '(choice (const :tag "Use artifact name" nil)
                 (string :tag "Context name")
                 (function :tag "Resolver function"))
  :group 'java-kit)

(defcustom java-kit-tomcat-build-task nil
  "Build task and arguments used before deploying to Tomcat.
Nil uses Maven `package -DskipTests' or Gradle `war -x test'."
  :type '(choice (const :tag "Build-system default" nil) string)
  :group 'java-kit)

(defcustom java-kit-tomcat-war nil
  "WAR to deploy, relative to the module root or an absolute path.
Nil finds the newest WAR in target or build/libs."
  :type '(choice (const :tag "Find built WAR" nil) file)
  :group 'java-kit)

(cl-defstruct (java-kit-app--service
               (:constructor java-kit-app--service-create))
  "State for one java-kit-managed process."
  key kind context process status debug port debug-port source-buffer base
  ready-regexp output-tail on-success)

(defvar java-kit-app--services (make-hash-table :test #'equal)
  "Project-scoped services started by java-kit.")

(defvar java-kit-app--mode-line nil
  "Mode-line text describing live java-kit services.")
(put 'java-kit-app--mode-line 'risky-local-variable t)

(defvar java-kit-app--mode-line-entry '("" java-kit-app--mode-line)
  "Entry installed in `global-mode-string' while services are live.")

(defun java-kit-app--safe-name (name)
  "Return NAME sanitized for a generated directory component."
  (let ((safe (replace-regexp-in-string
               "[^[:alnum:]._-]+" "-" (or name ""))))
    (if (string-empty-p safe) "project" safe)))

(defun java-kit-tomcat-project-base (context)
  "Return the isolated Tomcat runtime base for CONTEXT."
  (let* ((scope (java-kit--module-scope context))
         (name (java-kit-app--safe-name (plist-get context :name)))
         (hash (substring (secure-hash 'sha1 scope) 0 8)))
    (expand-file-name
     (format "%s-%s-%d" name hash java-kit-tomcat-port)
     java-kit-tomcat-instance-directory)))

(defun java-kit-app--managed-tomcat-base-p (base)
  "Return non-nil when BASE belongs to java-kit's instance directory."
  (let ((instances
         (file-name-as-directory
          (expand-file-name java-kit-tomcat-instance-directory)))
        (base (file-name-as-directory (expand-file-name base))))
    (string-prefix-p instances base)))

(defun java-kit-app--key (context kind)
  "Return the registry key for CONTEXT and service KIND."
  (cons kind (java-kit--module-scope context)))

(defun java-kit-app--live-service (context kind)
  "Return the live KIND service for CONTEXT, if any."
  (let* ((key (java-kit-app--key context kind))
         (service (gethash key java-kit-app--services)))
    (cond
     ((and service
           (process-live-p (java-kit-app--service-process service)))
      service)
     (service
      (remhash key java-kit-app--services)
      nil))))

(defun java-kit-app--service-label (service)
  "Return a concise mode-line label for SERVICE."
  (let ((name (pcase (java-kit-app--service-kind service)
                ('spring-boot "Boot")
                ('tomcat "Tomcat")
                (_ "Java")))
        (status (java-kit-app--service-status service))
        (port (java-kit-app--service-port service)))
    (format "%s:%s%s"
            name
            (if (eq status 'running) port status)
            (if (java-kit-app--service-debug service) "*" ""))))

(defun java-kit-app--refresh-mode-line ()
  "Refresh the global summary of java-kit application services."
  (let (services)
    (maphash
     (lambda (_key service)
       (when (and (memq (java-kit-app--service-kind service)
                         '(spring-boot tomcat))
                  (process-live-p (java-kit-app--service-process service)))
         (push service services)))
     java-kit-app--services)
    (setq java-kit-app--mode-line
          (when services
            (format " JKit[%s]"
                    (mapconcat #'java-kit-app--service-label services ","))))
    (if services
        (unless (member java-kit-app--mode-line-entry global-mode-string)
          (setq global-mode-string
                (append global-mode-string
                        (list java-kit-app--mode-line-entry))))
      (setq global-mode-string
            (delete java-kit-app--mode-line-entry global-mode-string)))
    (force-mode-line-update t)))

(defun java-kit-app--notify (title body)
  "Report lifecycle event BODY under TITLE."
  (message "%s: %s" title body)
  (when (and java-kit-app-notifications
             (or (featurep 'notifications)
                 (require 'notifications nil t))
             (fboundp 'notifications-notify))
    (condition-case nil
        (notifications-notify :title title :body body)
      (error nil))))

(defun java-kit-app--auto-attach (service)
  "Attach Dape when configured for debug SERVICE."
  (when (and java-kit-app-auto-debug-attach
             (java-kit-app--service-debug service))
    (let ((source (java-kit-app--service-source-buffer service))
          (port (java-kit-app--service-debug-port service)))
      (if (buffer-live-p source)
          (with-current-buffer source
            (condition-case error-data
                (java-kit-dape-attach port)
              (error
               (message "java-kit Dape attach failed: %s"
                        (error-message-string error-data)))))
        (message "java-kit cannot auto-attach: source buffer was closed")))))

(defun java-kit-app--mark-ready (service)
  "Mark SERVICE as running and report readiness.
Only a starting service can become ready; output printed while stopping
may repeat the startup message."
  (when (eq (java-kit-app--service-status service) 'starting)
    (setf (java-kit-app--service-status service) 'running)
    (java-kit-app--refresh-mode-line)
    (java-kit-app--notify
     (pcase (java-kit-app--service-kind service)
       ('spring-boot "Spring Boot")
       ('tomcat "Tomcat")
       (_ "Java service"))
     (format "ready on port %d%s"
             (java-kit-app--service-port service)
             (if (java-kit-app--service-debug service)
                 (format "; JDWP %d"
                         (java-kit-app--service-debug-port service))
               "")))
    (java-kit-app--auto-attach service)))

(defun java-kit-app--process-filter (service process output)
  "Insert PROCESS OUTPUT and update readiness for SERVICE."
  (compilation-filter process output)
  (when-let* ((regexp (java-kit-app--service-ready-regexp service)))
    (let* ((combined (concat (or (java-kit-app--service-output-tail service)
                                 "")
                             output))
           (tail-start (max 0 (- (length combined) 4096))))
      (setf (java-kit-app--service-output-tail service)
            (substring combined tail-start))
      (when (string-match-p regexp combined)
        (java-kit-app--mark-ready service)))))

(defun java-kit-app--process-sentinel (service process event)
  "Handle PROCESS EVENT for SERVICE."
  (when (memq (process-status process) '(exit signal failed closed))
    (let* ((key (java-kit-app--service-key service))
           (current (gethash key java-kit-app--services))
           (stopping (process-get process 'java-kit-app-stopping))
           (success (and (eq (process-status process) 'exit)
                         (zerop (process-exit-status process)))))
      (when (eq current service)
        (remhash key java-kit-app--services))
      (java-kit-app--refresh-mode-line)
      (cond
       ((and success (java-kit-app--service-on-success service))
        (funcall (java-kit-app--in-buffer
                  (java-kit-app--service-source-buffer service)
                  (java-kit-app--service-on-success service))))
       ((and (not stopping) (not success))
        (java-kit-app--notify
         "java-kit process"
         (format "%s failed: %s"
                 (java-kit-app--service-kind service)
                 (string-trim event)))))
      (java-kit-app--finish-stop process))))

(cl-defun java-kit-app--start-process
    (context kind command status
             &key ready-regexp debug port debug-port base environment
             source-buffer on-success)
  "Start COMMAND for CONTEXT and register it as KIND with STATUS.

READY-REGEXP marks the process running.  DEBUG, PORT, and DEBUG-PORT describe
its endpoints.  BASE identifies an external server runtime instance.
ENVIRONMENT overrides its subprocess environment, SOURCE-BUFFER retains editor
context, and ON-SUCCESS runs after a successful finite process."
  (when (java-kit-app--live-service context kind)
    (user-error "%s is already active for %s"
                kind (plist-get context :name)))
  (unless (java-kit--command-available-p (car command))
    (user-error "Program is not executable: %s" (car command)))
  (let* ((key (java-kit-app--key context kind))
         (scope (java-kit--module-scope context))
         (buffer-name (format "*java-kit %s:%s*"
                              kind (plist-get context :name)))
         (buffer (get-buffer-create buffer-name))
         (process-environment
          (or environment (java-kit-project-process-environment context)))
         service)
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer))
      (compilation-mode)
      (setq default-directory scope))
    (let* ((default-directory scope)
           (process
            (make-process
             :name (format "java-kit-%s-%s"
                           kind (substring (secure-hash 'sha1 scope) 0 8))
             :buffer buffer
             :command command
             :connection-type 'pipe
             :noquery t
             :filter (lambda (process output)
                       (java-kit-app--process-filter service process output))
             :sentinel (lambda (process event)
                         (java-kit-app--process-sentinel
                          service process event)))))
      (setq service
            (java-kit-app--service-create
             :key key :kind kind :context context :process process
             :status status :debug debug :port port :debug-port debug-port
             :source-buffer (or source-buffer (current-buffer))
             :base base
             :ready-regexp ready-regexp :output-tail ""
             :on-success on-success))
      (puthash key service java-kit-app--services)
      (java-kit-app--refresh-mode-line)
      (display-buffer buffer)
      service)))

(defun java-kit-app--in-buffer (buffer function)
  "Return a thunk calling FUNCTION in BUFFER, the buffer that requested it.
Process callbacks otherwise run in an arbitrary buffer, which would resolve
buffer-local settings such as the project JDK for the wrong project.  When
BUFFER has been killed those settings are gone, so the thunk reports that
and does nothing instead of falling back to whichever buffer is current."
  (lambda ()
    (cond
     ((null buffer) (funcall function))
     ((buffer-live-p buffer) (with-current-buffer buffer (funcall function)))
     (t (message "java-kit: skipped a pending action; its source buffer was closed")))))

(defun java-kit-app--finish-stop (process)
  "Run the continuations waiting for PROCESS to stop, once."
  (when-let* ((timer (process-get process 'java-kit-app-kill-timer)))
    (cancel-timer timer)
    (process-put process 'java-kit-app-kill-timer nil))
  (let ((callbacks (process-get process 'java-kit-app-on-stopped)))
    (process-put process 'java-kit-app-on-stopped nil)
    (dolist (callback callbacks)
      (condition-case error-data
          (funcall callback)
        (error (message "java-kit stop continuation failed: %s"
                        (error-message-string error-data)))))))

(defun java-kit-app--kill (service)
  "Kill SERVICE's process, which did not exit after being asked to."
  (let ((process (java-kit-app--service-process service)))
    (when (process-live-p process)
      (message "java-kit: %s did not exit within %s seconds; killing it"
               (java-kit-app--service-kind service)
               java-kit-app-stop-timeout)
      (delete-process process))
    (when (eq service (gethash (java-kit-app--service-key service)
                               java-kit-app--services))
      (remhash (java-kit-app--service-key service) java-kit-app--services))
    (java-kit-app--refresh-mode-line)
    (java-kit-app--finish-stop process)))

(defun java-kit-app--stop (context kind &optional quiet on-stopped)
  "Stop java-kit's tracked KIND process for CONTEXT.

Ask the process to terminate, so the application can run its shutdown
hooks, and kill it only after `java-kit-app-stop-timeout' seconds.  Call
ON-STOPPED once the process has exited, or at once when none is running.
When QUIET is non-nil, do not report that no matching process exists.
ON-STOPPED runs in the buffer that requested the stop.
Return non-nil when a live process is being stopped."
  (if-let* ((service (java-kit-app--live-service context kind))
            (process (java-kit-app--service-process service)))
      (progn
        (unless (process-get process 'java-kit-app-stopping)
          (process-put process 'java-kit-app-stopping t)
          (process-put process 'java-kit-app-on-stopped
                       (list (lambda ()
                               (message "Stopped %s for %s"
                                        kind (plist-get context :name)))))
          (process-put process 'java-kit-app-kill-timer
                       (run-at-time java-kit-app-stop-timeout nil
                                    #'java-kit-app--kill service))
          (setf (java-kit-app--service-status service) 'stopping)
          (java-kit-app--refresh-mode-line)
          (signal-process process 'SIGTERM))
        (when on-stopped
          (process-put process 'java-kit-app-on-stopped
                       (append (process-get process 'java-kit-app-on-stopped)
                               (list (java-kit-app--in-buffer
                                      (current-buffer) on-stopped)))))
        t)
    (unless quiet
      (message "No java-kit %s process is active for %s"
               kind (plist-get context :name)))
    (when on-stopped
      (funcall on-stopped))
    nil))

(defun java-kit-app--build-arguments (context purpose)
  "Return build arguments for CONTEXT and PURPOSE."
  (let ((task (pcase purpose
                ('spring-boot java-kit-spring-boot-build-task)
                ('tomcat java-kit-tomcat-build-task))))
    (append
     (java-kit--build-command context)
     (if task
         (split-string-and-unquote task)
       (pcase (cons (plist-get context :build-system) purpose)
         (`(maven . ,(or 'spring-boot 'tomcat)) '("package" "-DskipTests"))
         (`(gradle . spring-boot) '("bootJar" "-x" "test"))
         (`(gradle . tomcat) '("war" "-x" "test"))
         (_ (user-error "Unsupported build system for %s" purpose)))))))

(defun java-kit--artifact-path (file context)
  "Resolve explicit artifact FILE in CONTEXT, or return nil when unset."
  (when file
    (let ((path (expand-file-name file (plist-get context :module-root))))
      (unless (and (file-regular-p path) (file-readable-p path))
        (user-error "Artifact is not a readable file: %s" path))
      path)))

(defun java-kit-app--newest-artifact
    (directory regexp excluded-regexp &optional predicate)
  "Return the newest file in DIRECTORY matching REGEXP but not EXCLUDED-REGEXP.
When PREDICATE is non-nil, the file must also satisfy it."
  (when (file-directory-p directory)
    (car
     (sort
      (seq-remove
       (lambda (file)
         (or (and excluded-regexp
                  (string-match-p excluded-regexp
                                  (file-name-nondirectory file)))
             (and predicate (not (funcall predicate file)))))
       (directory-files directory t regexp))
      (lambda (first second)
        (time-less-p
         (file-attribute-modification-time (file-attributes second))
         (file-attribute-modification-time (file-attributes first))))))))

(defun java-kit-app--executable-jar-p (jar)
  "Return non-nil when JAR's manifest declares a `Main-Class'.
Sources, javadoc and test JARs carry no launcher, and a JAR without a
readable manifest cannot be started with `java -jar' either.  Names cannot
tell these apart, since a project may call its application `service-tests'.
Without `unzip' nothing can be judged, so every JAR qualifies."
  (or (not (executable-find "unzip"))
      (with-temp-buffer
        (and (zerop (call-process "unzip" nil t nil "-p" jar
                                  "META-INF/MANIFEST.MF"))
             (progn (goto-char (point-min))
                    (re-search-forward "^Main-Class:" nil t))))))

(defun java-kit-app--spring-boot-jar (context)
  "Return the built Spring Boot JAR for CONTEXT."
  (or (java-kit--artifact-path java-kit-spring-boot-jar context)
      (let* ((root (plist-get context :module-root))
             (build-system (plist-get context :build-system))
             (directory (pcase build-system
                          ('maven (expand-file-name "target" root))
                          ('gradle (expand-file-name "build/libs" root))))
             (jar (java-kit-app--newest-artifact
                   directory "\\.jar\\'" "\\(?:-plain\\|-original\\)\\.jar\\'"
                   #'java-kit-app--executable-jar-p)))
        (or jar
            (user-error "No runnable Spring Boot JAR found under %s" directory)))))

(defun java-kit-app--spring-command (context jar debug)
  "Return the Spring Boot command for CONTEXT, JAR, and DEBUG mode."
  (append
   (list (java-kit--project-java-program context))
   java-kit-spring-boot-jvm-arguments
   (when debug
     (list
      (format
       "-agentlib:jdwp=transport=dt_socket,server=y,suspend=n,address=%d"
       java-kit-spring-boot-debug-port)))
   (list "-jar" jar)
   java-kit-spring-boot-arguments))

(defun java-kit-app--start-spring (context debug source-buffer)
  "Start a built Spring Boot app for CONTEXT in DEBUG mode from SOURCE-BUFFER."
  (let ((jar (java-kit-app--spring-boot-jar context)))
    (java-kit-app--start-process
     context 'spring-boot
     (java-kit-app--spring-command context jar debug)
     'starting
     :ready-regexp "Started .* in"
     :debug debug
     :port java-kit-spring-boot-port
     :debug-port (and debug java-kit-spring-boot-debug-port)
     :source-buffer source-buffer)))

(defun java-kit-app--run-spring (context debug source-buffer)
  "Build, then run CONTEXT's Spring Boot module in DEBUG mode from SOURCE-BUFFER."
  (when (java-kit-app--live-service context 'spring-boot)
    (user-error "Spring Boot is already active for %s"
                (plist-get context :name)))
  (java-kit-app--start-process
   context 'spring-build
   (java-kit-app--build-arguments context 'spring-boot)
   'building
   :source-buffer source-buffer
   :on-success
   (lambda ()
     (java-kit-app--start-spring context debug source-buffer))))

;;;###autoload
(defun java-kit-spring-boot-run (&optional debug)
  "Build and run the current Spring Boot module.

With prefix argument DEBUG, enable JDWP on
`java-kit-spring-boot-debug-port'."
  (interactive "P")
  (java-kit-app--run-spring (java-kit-project-context) debug
                            (current-buffer)))

;;;###autoload
(defun java-kit-spring-boot-stop ()
  "Stop the Spring Boot process started for the current module."
  (interactive)
  (java-kit-app--stop (java-kit-project-context) 'spring-boot))

;;;###autoload
(defun java-kit-spring-boot-restart (&optional debug)
  "Restart the current Spring Boot module, rebuilding it first.

With prefix argument DEBUG, enable JDWP."
  (interactive "P")
  (let ((context (java-kit-project-context))
        (source (current-buffer)))
    (java-kit-app--stop
     context 'spring-boot t
     (lambda ()
       (java-kit-app--run-spring context debug source)))))

(defun java-kit-app--tomcat-home-p (directory)
  "Return non-nil when DIRECTORY contains a Tomcat launcher."
  (and (stringp directory)
       (file-directory-p directory)
       (file-regular-p (expand-file-name "bin/catalina.sh" directory))))

(defun java-kit-app--tomcat-launcher-home ()
  "Return the Tomcat home containing `catalina.sh' on PATH."
  (when-let* ((launcher (executable-find "catalina.sh")))
    (let* ((launcher (expand-file-name launcher))
           (home (file-name-directory
                  (directory-file-name (file-name-directory launcher)))))
      (or (and (java-kit-app--tomcat-home-p home)
               (directory-file-name home))
          (let* ((real-launcher (file-truename launcher))
                 (real-home
                  (file-name-directory
                   (directory-file-name
                    (file-name-directory real-launcher)))))
            (and (java-kit-app--tomcat-home-p real-home)
                 (directory-file-name real-home)))))))

(defun java-kit-app--tomcat-installations ()
  "Return valid Tomcat homes in platform-standard locations."
  (let ((patterns
         (pcase system-type
           ('darwin
            '("/opt/homebrew/opt/tomcat*/libexec"
              "/usr/local/opt/tomcat*/libexec"))
           ('gnu/linux
            '("/opt/tomcat*" "/opt/apache-tomcat-*"
              "/usr/local/tomcat*" "/usr/local/apache-tomcat-*"
              "/usr/share/tomcat*")))))
    (delete-dups
     (seq-filter
      #'java-kit-app--tomcat-home-p
      (mapcan (lambda (pattern)
                (file-expand-wildcards pattern t))
              patterns)))))

(defun java-kit-app--user-tomcat-installations ()
  "Return Linux Tomcat homes installed directly under the user's home."
  (when (eq system-type 'gnu/linux)
    (delete-dups
     (seq-filter
      #'java-kit-app--tomcat-home-p
      (mapcan (lambda (pattern)
                (file-expand-wildcards (expand-file-name pattern "~") t))
              '("tomcat*" "apache-tomcat-*"))))))

(defun java-kit-detect-tomcat-home (&optional _context)
  "Return an unambiguous Tomcat installation for the current system.

Honor `CATALINA_HOME' first, then a `catalina.sh' on PATH, a user-local
installation, and finally conventional macOS Homebrew or Linux installation
locations.  _CONTEXT is accepted so this function can be used directly as a
project-aware customization resolver."
  (let ((environment-home (getenv "CATALINA_HOME")))
    (cond
     ((and environment-home (not (string-empty-p environment-home)))
      (unless (java-kit-app--tomcat-home-p environment-home)
        (user-error "CATALINA_HOME is not a Tomcat installation: %s"
                    environment-home))
      (directory-file-name (expand-file-name environment-home)))
     ((java-kit-app--tomcat-launcher-home))
     (t
      (pcase (or (java-kit-app--user-tomcat-installations)
                 (java-kit-app--tomcat-installations))
        ('nil nil)
        (`(,home) (directory-file-name (expand-file-name home)))
        (homes
         (user-error "Multiple Tomcat installations found: %s"
                     (string-join homes ", "))))))))

(defun java-kit-app--tomcat-home (context)
  "Resolve and validate the Tomcat home for CONTEXT."
  (let ((home (java-kit--configured-value java-kit-tomcat-home context)))
    (unless (and (stringp home) (not (string-empty-p home)))
      (user-error
       "Could not detect Tomcat; configure `java-kit-tomcat-home'"))
    (setq home (directory-file-name (expand-file-name home)))
    (unless (java-kit-app--tomcat-home-p home)
      (user-error "Tomcat catalina.sh is missing under %s" home))
    home))

(defun java-kit-app--tomcat-java-home (context)
  "Resolve and validate the optional Tomcat JDK for CONTEXT."
  (when-let* ((home (java-kit--configured-value
                     java-kit-tomcat-java-home context)))
    (unless (and (stringp home) (not (string-empty-p home)))
      (user-error "Invalid `java-kit-tomcat-java-home': %S" home))
    (setq home (directory-file-name (expand-file-name home)))
    (unless (java-kit--valid-java-home-p home)
      (user-error "Tomcat JDK home is not a full JDK: %s" home))
    home))

(defun java-kit-app--prepare-managed-tomcat-base (home base)
  "Prepare java-kit's managed Tomcat BASE from installation HOME."
  (let ((source-conf (expand-file-name "conf" home))
        (target-conf (expand-file-name "conf" base))
        (server-conf (expand-file-name "conf/server.xml" home))
        staging-conf)
    (unless (file-directory-p source-conf)
      (user-error "Tomcat conf directory is missing under %s" home))
    (unless (file-readable-p server-conf)
      (user-error
       (concat "Tomcat configuration is not readable: %s; grant this user "
               "read access or configure a readable `java-kit-tomcat-home'")
       server-conf))
    (condition-case error-data
        (progn
          (make-directory base t)
          (unless (file-exists-p (expand-file-name "server.xml" target-conf))
            ;; Match Tomcat's makebase.sh default: a fresh base inherits the
            ;; installation's top-level configuration files, not Host-specific
            ;; context descriptors such as conf/Catalina/localhost/*.xml.
            ;; Assemble the configuration beside the target first so a failed
            ;; copy cannot leave a managed base that looks complete.
            (setq staging-conf
                  (make-temp-file (expand-file-name ".conf-" base) t))
            (unwind-protect
                (progn
                  (dolist (source
                           (directory-files
                            source-conf t directory-files-no-dot-files-regexp))
                    (when (file-regular-p source)
                      (copy-file
                       source
                       (expand-file-name
                        (file-name-nondirectory source) staging-conf)
                       nil t)))
                  (unless (file-exists-p
                           (expand-file-name "server.xml" staging-conf))
                    (user-error "Tomcat server.xml could not be copied from %s"
                                source-conf))
                  (when (file-directory-p target-conf)
                    (delete-directory target-conf t))
                  (rename-file staging-conf target-conf)
                  (setq staging-conf nil))
              (when (and staging-conf (file-directory-p staging-conf))
                (ignore-errors (delete-directory staging-conf t)))))
          (dolist (directory '("logs" "temp" "webapps" "work"))
            (make-directory (expand-file-name directory base) t)))
      (file-error
       (user-error "Could not prepare Tomcat base %s: %s"
                   base (error-message-string error-data))))))

(defun java-kit-app--tomcat-base (context home)
  "Resolve and validate the Tomcat runtime base for CONTEXT and HOME."
  (let* ((configured
          (java-kit--configured-value java-kit-tomcat-base context))
         (environment-base (getenv "CATALINA_BASE"))
         (base (or configured
                   (and environment-base
                        (not (string-empty-p environment-base))
                        environment-base)
                   home)))
    (setq base (directory-file-name (expand-file-name base)))
    (when (java-kit-app--managed-tomcat-base-p base)
      (java-kit-app--prepare-managed-tomcat-base home base))
    (unless (file-directory-p (expand-file-name "conf" base))
      (user-error "Tomcat conf directory is missing under %s" base))
    (unless (file-directory-p (expand-file-name "webapps" base))
      (user-error "Tomcat webapps directory is missing under %s" base))
    (unless (file-writable-p (expand-file-name "webapps" base))
      (user-error "Tomcat webapps directory is not writable under %s" base))
    base))

(defun java-kit-app--tomcat-command (home debug)
  "Return the foreground Tomcat command under HOME for DEBUG mode."
  (let ((script (expand-file-name "bin/catalina.sh" home)))
    (append (if (file-executable-p script) (list script) (list "sh" script))
            (if debug '("jpda" "run") '("run")))))

(defun java-kit-app--tomcat-process-environment (context home base debug)
  "Return the Tomcat environment for CONTEXT, HOME, BASE, and DEBUG mode."
  (let* ((environment (java-kit-project-process-environment context))
         (tomcat-java-home (java-kit-app--tomcat-java-home context)))
    (when tomcat-java-home
      (setq environment
            (java-kit--environment-with-java-home
             tomcat-java-home environment)))
    (setq environment
          (java-kit--environment-merge
           environment
           (list (concat "CATALINA_HOME=" home)
                 (concat "CATALINA_BASE=" base))))
    (if debug
        (java-kit--environment-merge
         environment
         (list (format "JPDA_ADDRESS=%d" java-kit-tomcat-debug-port)))
      environment)))

(defun java-kit-app--tomcat-conflict (base port)
  "Return a live java-kit Tomcat service using BASE or PORT."
  (let (found)
    (maphash
     (lambda (_key service)
       (when (and (eq (java-kit-app--service-kind service) 'tomcat)
                  (or (equal base (java-kit-app--service-base service))
                      (equal port (java-kit-app--service-port service)))
                  (process-live-p (java-kit-app--service-process service)))
         (setq found service)))
     java-kit-app--services)
    found))

(defun java-kit-app--reset-managed-tomcat-deployment (base)
  "Reset deployment state when BASE is managed by java-kit."
  (when (java-kit-app--managed-tomcat-base-p base)
    (dolist (directory '("webapps" "work"))
      (let ((path (expand-file-name directory base)))
        (when (file-directory-p path)
          (delete-directory path t))
        (make-directory path t)))))

(defun java-kit-app--war (context)
  "Return the built WAR artifact for CONTEXT."
  (or (java-kit--artifact-path java-kit-tomcat-war context)
      (let* ((root (plist-get context :module-root))
             (directory
              (pcase (plist-get context :build-system)
                ('maven (expand-file-name "target" root))
                ('gradle (expand-file-name "build/libs" root))))
             (war (java-kit-app--newest-artifact
                   directory "\\.war\\'" "\\(?:-sources\\|-javadoc\\)\\.war\\'")))
        (or war (user-error "No WAR artifact found under %s" directory)))))

(defun java-kit-app--deploy-war (context base)
  "Copy CONTEXT's built WAR into Tomcat BASE and return its destination."
  (let* ((war (java-kit-app--war context))
         (configured-name
          (java-kit--configured-value java-kit-tomcat-context-name context))
         (file-name
          (if (and configured-name (not (string-empty-p configured-name)))
              (concat configured-name ".war")
            (file-name-nondirectory war)))
         (destination (expand-file-name file-name
                                        (expand-file-name "webapps" base))))
    (java-kit-app--reset-managed-tomcat-deployment base)
    (copy-file war destination t)
    destination))

(defun java-kit-app--start-tomcat (context home base debug source-buffer)
  "Start Tomcat HOME and BASE for CONTEXT in DEBUG mode from SOURCE-BUFFER."
  (when-let* ((conflict
               (java-kit-app--tomcat-conflict base java-kit-tomcat-port)))
    (user-error "Tomcat base %s or port %d is already managed for %s"
                base java-kit-tomcat-port
                (plist-get (java-kit-app--service-context conflict) :name)))
  (let ((environment
         (java-kit-app--tomcat-process-environment
          context home base debug)))
    (java-kit-app--start-process
     context 'tomcat (java-kit-app--tomcat-command home debug)
     'starting
     :ready-regexp "Server startup in"
     :debug debug
     :port java-kit-tomcat-port
     :debug-port (and debug java-kit-tomcat-debug-port)
     :base base
     :environment environment
     :source-buffer source-buffer)))

(defun java-kit-app--stop-tomcat-owners (context base then)
  "Stop the Tomcat services holding CONTEXT's slot or BASE's port, then THEN.
Check again after each exit: a deployment queued behind the same stop may
have started a service meanwhile, and the latest deployment wins."
  (if-let* ((service (or (java-kit-app--live-service context 'tomcat)
                         (java-kit-app--tomcat-conflict
                          base java-kit-tomcat-port))))
      (java-kit-app--stop
       (java-kit-app--service-context service) 'tomcat t
       (lambda ()
         (java-kit-app--stop-tomcat-owners context base then)))
    (funcall then)))

;;;###autoload
(defun java-kit-tomcat-deploy (&optional debug)
  "Build and deploy the current WAR, then start its configured Tomcat.

With prefix argument DEBUG, start Tomcat in JPDA mode."
  (interactive "P")
  (let* ((context (java-kit-project-context))
         (home (java-kit-app--tomcat-home context))
         (base (java-kit-app--tomcat-base context home))
         (source-buffer (current-buffer)))
    (java-kit-app--start-process
     context 'tomcat-build
     (java-kit-app--build-arguments context 'tomcat)
     'building
     :source-buffer source-buffer
     :on-success
     (lambda ()
       (java-kit-app--stop-tomcat-owners
        context base
        (lambda ()
          (let ((destination (java-kit-app--deploy-war context base)))
            (message "Deployed %s" destination))
          (java-kit-app--start-tomcat
           context home base debug source-buffer)))))))

;;;###autoload
(defun java-kit-tomcat-stop ()
  "Stop the Tomcat process started for the current module."
  (interactive)
  (java-kit-app--stop (java-kit-project-context) 'tomcat))

;;;###autoload
(defun java-kit-tomcat-restart (&optional debug)
  "Rebuild and redeploy the current WAR, then restart Tomcat.

With prefix argument DEBUG, enable JPDA."
  (interactive "P")
  (java-kit-tomcat-deploy debug))

;;;###autoload
(defun java-kit-app-status ()
  "Display and return live java-kit services for the current module."
  (interactive)
  (let* ((context (java-kit-project-context))
         (scope (java-kit--module-scope context))
         services)
    (maphash
     (lambda (_key service)
       (when (and (equal scope
                         (java-kit--module-scope
                          (java-kit-app--service-context service)))
                  (process-live-p (java-kit-app--service-process service)))
         (push (list :kind (java-kit-app--service-kind service)
                     :status (java-kit-app--service-status service)
                     :debug (java-kit-app--service-debug service)
                     :port (java-kit-app--service-port service)
                     :debug-port
                     (java-kit-app--service-debug-port service))
               services)))
     java-kit-app--services)
    (setq services (nreverse services))
    (if services
        (message "%s"
                 (mapconcat
                  (lambda (service)
                    (format "%s=%s"
                            (plist-get service :kind)
                            (plist-get service :status)))
                  services ", "))
      (message "No java-kit services are active for %s"
               (plist-get context :name)))
    services))

(provide 'java-kit-app)
;;; java-kit-app.el ends here
