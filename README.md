# uRT

uRT is a D runtime for firmware and host programs that need explicit control
over memory and hardware initialization. It provides program startup,
allocators, containers, timers, asynchronous I/O and device drivers.

Build your application with uRT in place of druntime and Phobos. There is no
garbage collector. Use `@nogc nothrow` code and handle errors explicitly.
The default build terminates on a throw. If a dependency needs the standard
D runtime, it will need porting.

## Run a first program

On x86-64 Windows, install DMD with the Microsoft C++ linker and Windows SDK,
GNU Make and Git Bash. Open Git Bash in the repository root. Check that
`dmd` and `make` are on your PATH. This example was tested with DMD 2.112.0-beta.1
and GNU Make 3.81.

Save this as `hello.d` in the repository root.

```d
import urt.driver : urt_platform_init;
import urt.io : writeln;

extern(C) void app_init_drivers() nothrow @nogc
{
    urt_platform_init();
}

void main() nothrow @nogc
{
    writeln("Hello from uRT");
}
```

Save this as `hello.mk`. Start the compiler command with a tab.
[`platforms.mk`](platforms.mk) selects the runtime sources, configuration
and compiler flags for the host.

```makefile
URT_SRCDIR := src
include platforms.mk

hello:
	"$(DC)" $(DFLAGS) -ofhello.exe hello.d $(URT_SOURCES)
```

Run these commands.

```sh
make -f hello.mk hello COMPILER=dmd CONFIG=debug BUILD_ID=hello
./hello.exe
```

You should see `Hello from uRT`.

## How startup works

[uRT's C entry point](src/urt/package.d) sets up the main thread and clock,
then calls your `app_init_drivers` **before D module constructors run**.
Keep the hook independent of state set by those constructors.

For a board, call `urt_platform_init()` followed by the initialization functions
for the drivers you use. Alternatively, call [`urt_standard_init()`](src/urt/driver/package.d)
for the standard set. Unit tests call `urt_platform_init()` directly and skip
the application hook.

After module constructors, uRT calls your D `main`. On normal return it flushes
standard output, runs module destructors and shuts down asynchronous work.

## Further reading

- [Build settings](platforms.mk) and [default runtime configuration](config/urt_config.d).
  If you supply your own flags, disable class invariants with
  `-check=invariant=off` for DMD or `--enable-invariants=false` for LDC.
- [Device drivers](src/urt/driver) and [ESP-IDF integration](src/urt/driver/esp32/README.md)
- [Parsing and formatting durations](reference/durations.md)
- [Class casts and exception limitations](reference/class-casts.md)

[MIT license](LICENSE)
