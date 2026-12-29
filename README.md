# java-kit

Java development tools for Emacs, using Eglot with JDTLS and Dape for debugging.

Build Maven and Gradle projects, run main classes and JUnit tests, create Java files, and manage Spring Boot and Tomcat processes from Emacs.

## Commands

| Task | Command or feature |
| --- | --- |
| Register and configure JDTLS | `java-kit-mode`, `java-kit-eglot-register` |
| Install or upgrade JDTLS | `java-kit-install-jdtls` |
| Install or upgrade JUnit Console | `java-kit-install-junit` |
| Detect or choose a project JDK | automatic resolution, `java-kit-select-project-jdk` |
| Build or run a build-tool test task | `java-kit-build`, `java-kit-test` |
| Run or debug a main class | `java-kit-run-main`, `java-kit-debug-main` |
| Run or debug a JUnit class/method | `java-kit-run-test`, `java-kit-debug-test` |
| Refresh the JDTLS project model | `java-kit-project-refresh` |
| Navigate into dependency classes | read-only `jdt://` materialization registered with Eglot |
| Create a Java class, record, enum, interface, annotation, or test | `java-kit-new-java-type` |
| Create Maven, Gradle, Spring, Micronaut, Quarkus, or Vert.x projects | `java-kit-new-project` |
| Build/run/stop/restart Spring Boot | `java-kit-spring-boot-run`, `java-kit-spring-boot-stop`, `java-kit-spring-boot-restart` |
| Build/deploy/stop/rebuild and restart Tomcat WARs | `java-kit-tomcat-deploy`, `java-kit-tomcat-stop`, `java-kit-tomcat-restart` |
| Attach a debugger to a listening JVM | `java-kit-dape-attach` |
| Replace changed classes in a Java debug session | automatic build events or `java-kit-hot-replace` |
| View managed service state | `java-kit-app-status` and the mode-line summary |

## Requirements

- Emacs 30.1 or newer
- A JDK for your project and a JDK that can start your version of JDTLS. [JDTLS 1.64](https://github.com/eclipse-jdtls/eclipse.jdt.ls/blob/v1.64.0/README.md#requirements) lists Java 25 as its minimum.
- Maven or Gradle unless the project supplies `mvnw` or `gradlew`
- `unzip` for projects downloaded from remote starter services
- Dape plus the Microsoft Java Debug JDTLS bundle for debug commands
- an external Tomcat installation for Tomcat commands

The [Eclipse JDTLS project](https://github.com/eclipse-jdtls/eclipse.jdt.ls) documents its runtime requirement and release archives. The [JUnit Console Launcher](https://docs.junit.org/current/running-tests/console-launcher.html) is distributed as a standalone executable JAR.

## Installation

With straight.el:

```emacs-lisp
(use-package java-kit
  :straight (:host github :repo "LuciusChen/java-kit")
  :hook ((java-mode java-ts-mode) . java-kit-mode))
```

Or from a local checkout (adjust the path):

```emacs-lisp
(use-package java-kit
  :load-path "~/repos/java-kit"
  :hook ((java-mode java-ts-mode) . java-kit-mode))
```

Opening a Java buffer enables `java-kit-mode` and starts Eglot. Set `java-kit-auto-start-eglot` to nil if you prefer to start Eglot manually.

## Tool installation

Tool downloads are always explicit:

- `M-x java-kit-install-jdtls` installs or upgrades the latest Eclipse milestone; customize `java-kit-jdtls-release-channel` for snapshots
- `M-x java-kit-install-junit` installs or upgrades the newest stable Java 8-compatible JUnit Platform 1.x release
- `M-x java-kit-tools-status` shows recorded installed versions

Both installers verify SHA-256 checksums before replacing an installation. JDTLS downloads run in the background and time out after `java-kit-install-download-timeout` seconds (default 600); a failed download leaves the existing installation intact. Use a prefix argument to reinstall the same version.

To follow JUnit's newest major instead of the Java 8-compatible line:

```emacs-lisp
(setopt java-kit-junit-release-line 'latest)
```

JUnit 6 requires Java 17 at runtime. An explicit `java-kit-junit-version` pin takes precedence over the release line.

With `java-kit-jdtls-command` nil, the installed `java-kit` launcher is preferred, followed by `jdtls` on `PATH`. Set an explicit command when JDTLS is managed elsewhere:

```emacs-lisp
(setopt java-kit-jdtls-command '("/path/to/jdtls"))
```

## JDK model

java-kit keeps tool, project, and container runtimes separate:

| Role | Setting | Consumers |
| --- | --- | --- |
| Tool JDK | `java-kit-jdtls-java-home` | JDTLS and its Microsoft Java Debug adapter bundle |
| Project JDK | `java-kit-project-java-home` | builds, direct runs, Spring Boot, and Dape Main/JUnit debug targets |
| Container JDK | `java-kit-tomcat-java-home` | Tomcat; nil reuses the project JDK |

For example, a Java 8 project can use JDK 25 for JDTLS and JDK 21 for Tomcat. Keep JDK 8 installed for builds and runs.

```emacs-lisp
(setopt java-kit-jdtls-java-home "/path/to/jdk-25"
        java-kit-tomcat-java-home "/path/to/jdk-21")
```

Each setting points to a JDK directory containing `bin/java` and `bin/javac`. On macOS this is usually the JDK bundle's `Contents/Home`. Emacs' global `JAVA_HOME` and `PATH` stay unchanged.

For project processes, `java-kit` checks an interactive per-module choice, an explicit customization, `org.gradle.java.home`, then these version declarations in order:

1. `.java-version`
2. `.tool-versions`
3. `.sdkmanrc`
4. Maven compiler settings in the module POM and its local parents: explicit plugin settings take precedence over compiler properties, and `release` over `source` and `target`
5. common Gradle toolchain and source-compatibility syntax

On macOS, project versions are resolved through `/usr/libexec/java_home`; on Linux, installed homes under `/usr/lib/jvm` are considered. JDKs outside those registries are found through `java-kit-jdk-search-patterns`, which by default covers Homebrew `openjdk`, SDKMAN, asdf, mise, and `~/.jdks`; they are searched after `JAVA_HOME` and the `java` on PATH. `M-x java-kit-select-project-jdk` records a choice only for the current build module, and `C-u M-x java-kit-select-project-jdk` clears it.

For a persistent project override, use `.dir-locals.el`:

```emacs-lisp
((java-mode . ((java-kit-project-java-home . "/path/to/project-jdk")))
 (java-ts-mode . ((java-kit-project-java-home . "/path/to/project-jdk"))))
```

## JDTLS and Java Debug

Launcher JVM arguments, initialization options, workspace location, and extension bundles are explicit customizations:

```emacs-lisp
(setopt java-kit-jdtls-jvm-arguments
        '("-Xmx4G" "-XX:+UseStringDeduplication")
        java-kit-jdtls-bundles
        '("/path/to/com.microsoft.java.debug.plugin-VERSION.jar"))
```

Each project has a separate JDTLS workspace, keyed by its full path. java-kit supplies the project JDK as `:settings :java :home` unless you set it explicitly. JDTLS may use a newer JDK on the module's build path. In a Java 8 Maven project, JDTLS 1.64 used JDK 11 for that path while `java-kit-run-main` ran on Java 8.

[JDTLS 1.64](https://github.com/eclipse-jdtls/eclipse.jdt.ls/blob/v1.64.0/CHANGELOG.md) imports the whole workspace by default. To import modules as you open files, enable experimental on-demand import before starting Eglot.

```emacs-lisp
(setopt java-kit-jdtls-extra-initialization-options
        '(:settings (:java (:import (:mode "ondemand")))))
```

If you already have initialization options, add `:import` under `:settings :java`. Set `:mode` to `"full"` to restore full import. Restart an existing session with `M-x eglot-shutdown` and `M-x eglot`.

The Java Debug adapter runs inside JDTLS. Main and JUnit debug sessions launch the application with the project JDK; attach sessions connect to an existing JVM over JDWP. See the [Microsoft Java Debug configuration](https://github.com/microsoft/vscode-java-debug/blob/main/Configuration.md) for launch and attach options.

`java-kit-eglot-register` also registers the `jdt://` file handler. Dependency class contents requested through `java/classFileContents` are cached as read-only Java files. Use `java-kit-clear-class-cache` to remove that cache, or `java-kit-jdt-uri-unregister` to remove the handler.

## Build, run, test, and refresh

- `M-x java-kit-build` prompts for a Maven or Gradle task
- `M-x java-kit-test` runs the build tool's `test` task
- `M-x java-kit-run-main` runs the class at point with the runtime classpath reported by JDTLS
- `M-x java-kit-run-test` runs the JUnit method at point, or its containing class, with the test classpath reported by JDTLS
- `M-x java-kit-project-refresh` asks JDTLS to reload the build file and rebuild its workspace model

Module wrappers take precedence over project-root wrappers, which take precedence over global tools. Commands run from the nearest build-module root while JDTLS workspace identity remains tied to the project root.

Modules with the same name have separate output buffers. In build, main, and JUnit buffers, `M-x recompile` reuses the JDK and environment from the last run in that buffer. Run the java-kit command again to pick up changed settings. Starting a build from a main or JUnit buffer keeps your `compilation-environment` without carrying over run-specific overrides.

Use these options when a project's build needs additional arguments, a different packaging task, or an explicit output file:

| Option | Default behavior |
| --- | --- |
| `java-kit-build-arguments` | No extra arguments; applies to `java-kit-build`, build-tool tests, and Spring Boot/Tomcat builds |
| `java-kit-spring-boot-build-task` | Maven `package -DskipTests` or Gradle `bootJar -x test` |
| `java-kit-tomcat-build-task` | Maven `package -DskipTests` or Gradle `war -x test` |
| `java-kit-spring-boot-jar` | Find the newest runnable JAR in `target` or `build/libs` |
| `java-kit-tomcat-war` | Find the newest WAR in `target` or `build/libs` |

For example, a Maven project that produces `dist/app.war` can use this `.dir-locals.el`:

```emacs-lisp
((nil . ((java-kit-build-arguments . ("-Pdev"))
         (java-kit-tomcat-build-task . "clean package -DskipTests")
         (java-kit-tomcat-war . "dist/app.war"))))
```

Each build argument is a separate string, passed before the task. A custom task replaces the default task and its flags. Artifact paths can be absolute or relative to the current module; a missing or unreadable file produces an error. Set an option to nil to restore its default.

These options apply to command-line builds. JDTLS uses its own project-import and incremental-build settings.

Program, JVM, and environment arguments are configurable without shell interpolation or global environment changes:

```emacs-lisp
(setopt java-kit-main-arguments '("--profile" "local")
        java-kit-main-jvm-arguments '("-Xmx2g")
        java-kit-main-environment '("APP_ENV=dev")
        java-kit-test-jvm-arguments '("-ea")
        java-kit-test-environment '("TEST_ENV=focused"))
```

Focused JUnit runs require `java-kit-junit-console-jar`; install it explicitly with `java-kit-install-junit`. A prefix argument to `java-kit-run-main` or `java-kit-run-test` routes to the corresponding Dape debug command.

## Debug launch preparation

`java-kit-debug-main` finds main classes in the current file and asks you to choose if there is more than one. Main and JUnit debug sessions use `integratedTerminal` so the program can read standard input. Set `java-kit-debug-console` to `"internalConsole"` for output in Dape's REPL instead.

Before launching, java-kit saves modified project files and asks JDTLS to compile. A failed, cancelled, or timed-out build prevents launch. The default `java-kit-debug-build-timeout` is 120 seconds. Set `java-kit-debug-build-before-launch` to nil if you compile separately. Attach sessions skip this build step.

You can keep editing while the build runs, but unsaved edits will not be included in the launched program. Closing or renaming the source buffer cancels the pending launch.

Dape restart reuses the previous launch options. Run the java-kit launch command again to rebuild or apply changed settings. Each module can have one active java-kit debug session, and only one new session can initialize at a time. A session that times out during initialization is closed.

## Creating files and projects

`java-kit-new-java-type` asks JDTLS for project source roots, then creates a class, record, enum, interface, annotation, or JUnit test from a small local template. It rejects invalid qualified names and existing destination files.

`java-kit-new-project` supports local Maven archetype generation, local Gradle `init`, and the official Spring Initializr, Micronaut Launch, Quarkus, and Eclipse Vert.x starter services. Remote dependency choices are loaded from each provider's current metadata. Downloaded ZIP entries are checked for path traversal before extraction, and an existing destination is never overwritten.

The remote integrations follow the providers' documented generators: [Spring Initializr](https://docs.spring.io/initializr/docs/current/reference/html/), [Micronaut Launch](https://launch.micronaut.io), [Quarkus Code](https://code.quarkus.io), and [Vert.x Starter](https://start.vertx.io).

## Spring Boot, Tomcat, and Dape

`java-kit-spring-boot-run` builds the module and launches its JAR with the project JDK. By default, it runs Maven `package -DskipTests` or Gradle `bootJar -x test`, then selects the newest JAR with a `Main-Class`, excluding `-plain` and `-original` JARs. Use `java-kit-spring-boot-build-task` and `java-kit-spring-boot-jar` to override those defaults.

Stop and restart affect the process started for the current module. Stopping sends SIGTERM and waits up to `java-kit-app-stop-timeout` seconds (default 10) before killing a process that has not exited. Restart waits for the old process to exit and uses the requesting buffer's project settings; closing that buffer cancels the restart.

Tomcat is detected from `CATALINA_HOME`, `catalina.sh` on `PATH`, or an unambiguous conventional macOS/Linux installation. Homebrew keeps configuration under `etc/tomcat@9`, but the installation home is its `libexec` directory:

```emacs-lisp
(setopt java-kit-tomcat-home "/opt/homebrew/opt/tomcat@9/libexec"
        java-kit-tomcat-context-name "ROOT")
```

By default, each build module gets an isolated writable `CATALINA_BASE` under `java-kit-tomcat-instance-directory`. Matching Tomcat's `makebase.sh` default, java-kit copies the detected installation's top-level `conf` files without inheriting installation-specific Host context descriptors under `conf/Catalina`, creates `logs`, `temp`, `webapps`, and `work`, then reuses that base for the module. The installed Tomcat remains the read-only `CATALINA_HOME`.

For a Linux package that follows [Tomcat's separate `CATALINA_HOME` and `CATALINA_BASE` model](https://tomcat.apache.org/tomcat-9.0-doc/introduction.html#CATALINA_HOME_and_CATALINA_BASE), the isolated default avoids requiring write access to the package-owned runtime. To opt into an existing system base explicitly:

```emacs-lisp
(setopt java-kit-tomcat-home "/usr/share/tomcat10"
        java-kit-tomcat-base "/var/lib/tomcat10")
```

Tomcat's runtime JDK is independent from the application's compilation JDK. This matters for legacy applications: a Java 8 WAR can run on a Tomcat package whose JSP compiler requires a newer Java runtime. Keep the project JDK at its declared version and configure only the container runtime:

```emacs-lisp
(setopt java-kit-tomcat-java-home "/usr/lib/jvm/java-21-openjdk")
```

Arch Linux's `tomcat9` package is detected under `/usr/share/tomcat9`; its top-level configuration files are copied from the package's `/etc/tomcat9` target into the project base. The Emacs user must be able to read those files. Arch normally grants this through the `tomcat9` group (`sudo usermod -aG tomcat9 "$USER"`, followed by a new login). Per-Host context descriptors and the package-owned `/var/lib/tomcat9/webapps` are not copied or modified by default.

`java-kit-tomcat-deploy` and `java-kit-tomcat-restart` check the Tomcat JDK before building. If the build fails or the selected WAR is missing or unreadable, the current server keeps running. Automatic discovery ignores directories and accepts any capitalization of `.war`. Once the WAR is ready, java-kit stops any managed Tomcat sharing the base or port, clears the previous deployment in a managed base, copies the WAR, and starts Tomcat. Set `java-kit-tomcat-base` to nil to use `CATALINA_BASE` or the installation home directly.

Use a prefix argument with Spring Boot run or Tomcat deploy/restart to enable JDWP. `java-kit-app-auto-debug-attach` attaches Dape after the readiness message by default; set it to nil to opt out. `java-kit-dape-attach` can also attach manually to any listening JDWP port through the JDTLS Java Debug adapter.

For Dape launch commands, the JDTLS debug-adapter transport port and the target JVM's JDWP port are separate.

Hot Code Replace is controlled by `java-kit-hot-code-replace-mode`: `auto` reacts to Java Debug's completed-build event, `manual` enables only `M-x java-kit-hot-replace`, and `never` disables replacement. If the debuggee is running, java-kit queues the standard Java Debug `redefineClasses` request and pauses it through Dape's public request API. It resumes all threads after replacement only when the stop matches its own VM-wide pause; a real breakpoint or exception stop remains paused. Structural JVM changes still require a restart.

## Default bindings

`java-kit-mode` uses the `C-c C-j` prefix:

- `b`: build task
- `t`: build-tool test task
- `m`: run main
- `u`: run focused JUnit test
- `r`: refresh JDTLS project model
- `d`: debug main
- `D`: debug focused JUnit test
- `h`: Hot Code Replace
- `j`: select project JDK
- `n`: create Java type
- `N`: create project

## Development

Run the complete test suite:

```sh
emacs -Q --batch -L . -L test --eval '(setq load-prefer-newer t)' \
  -l test/java-kit-test.el \
  -f ert-run-tests-batch-and-exit
```

Byte-compile all distributable modules:

```sh
emacs -Q --batch -L . -f batch-byte-compile \
  java-kit.el java-kit-debug.el java-kit-app.el \
  java-kit-install.el java-kit-new.el
```

The suite uses temporary directories and mocked protocol/process boundaries; it does not require a local JDK, Maven repository, active Eglot session, or running application server.

The Dape integration uses the public `dape-handle-event` and `dape-request` interfaces to track sessions started by java-kit.

With Dape available, also run the loopback protocol tests. They verify DAP launch arguments, session ownership, startup cancellation and restart behavior without a Java installation:

```sh
emacs -Q --batch -L . -L ../dape --eval '(setq load-prefer-newer t)' \
  -l test/java-kit-protocol-test.el -f ert-run-tests-batch-and-exit
```

## License

GPL-3.0-or-later.
