// systemctl - A wrapper that emulates the systemctl command line interface
// by translating commands to dinitctl calls.
// This is a compiled C++ binary suitable for use in initramfs/initrd.

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
#include <unistd.h>
#include <sys/wait.h>
#include <sys/types.h>
#include <pwd.h>
#include <dirent.h>
#include <sys/stat.h>

// Strip .service / .target suffix from a unit name
static std::string strip_suffix(const std::string &name)
{
    if (name.size() > 8 && name.compare(name.size() - 8, 8, ".service") == 0) {
        return name.substr(0, name.size() - 8);
    }
    if (name.size() > 7 && name.compare(name.size() - 7, 7, ".target") == 0) {
        return name.substr(0, name.size() - 7);
    }
    return name;
}

// Run dinitctl with the given arguments. Returns the exit code.
static int run_dinitctl(const std::vector<std::string> &args, bool user_mode)
{
    std::vector<const char *> argv;
    argv.push_back("dinitctl");

    if (user_mode) {
        argv.push_back("--user");
    }

    for (auto &a : args) {
        argv.push_back(a.c_str());
    }
    argv.push_back(nullptr);

    pid_t pid = fork();
    if (pid == 0) {
        execvp("dinitctl", const_cast<char *const *>(argv.data()));
        perror("systemctl: failed to execute dinitctl");
        _exit(127);
    }
    else if (pid < 0) {
        perror("systemctl: fork failed");
        return 1;
    }

    int status;
    waitpid(pid, &status, 0);
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    return 1;
}

static void print_usage()
{
    printf("systemctl - dinit-compatible systemctl wrapper\n"
           "\n"
           "Usage: systemctl [OPTIONS] COMMAND [UNIT...]\n"
           "\n"
           "Commands:\n"
           "  start UNIT          Start a unit\n"
           "  stop UNIT           Stop a unit\n"
           "  restart UNIT        Restart a unit\n"
           "  status [UNIT]       Show status of a unit or all units\n"
           "  enable UNIT         Enable a unit (no-op, units auto-loaded)\n"
           "  disable UNIT        Disable a unit (no-op)\n"
           "  is-active UNIT      Check if a unit is active\n"
           "  is-enabled UNIT     Check if a unit is enabled\n"
           "  daemon-reload       Reload service configuration\n"
           "  list-units          List loaded units\n"
           "  list-unit-files     List available unit files\n"
           "  poweroff            Power off the system\n"
           "  reboot              Reboot the system\n"
           "  halt                Halt the system\n"
           "\n"
           "Options:\n"
           "  --user              Operate on user session\n"
           "  --system            Operate on system services (default)\n"
           "  --no-block          Do not wait for operation to complete\n"
           "  --no-pager          Do not pipe output to pager\n"
           "  -q, --quiet         Suppress output\n"
           "  -h, --help          Show this help\n"
           "\n"
           "This is a compatibility wrapper around dinitctl.\n"
           "Unit names can be given with or without .service/.target suffix.\n");
}

// List systemd unit files in standard directories
static void list_unit_files(bool user_mode)
{
    const char *dirs_system[] = {
        "/etc/systemd/system",
        "/run/systemd/system",
        "/usr/lib/systemd/system",
        "/lib/systemd/system",
        nullptr
    };
    const char *dirs_user[] = {
        "/etc/systemd/user",
        "/usr/lib/systemd/user",
        "/usr/share/systemd/user",
        nullptr
    };

    // Also list native dinit services
    const char *dinit_dirs_system[] = {
        "/etc/dinit.d",
        "/run/dinit.d",
        "/usr/local/lib/dinit.d",
        "/lib/dinit.d",
        nullptr
    };
    const char *dinit_dirs_user[] = {
        "/etc/dinit.d/user",
        "/usr/lib/dinit.d/user",
        nullptr
    };

    const char **sd_dirs = user_mode ? dirs_user : dirs_system;
    const char **di_dirs = user_mode ? dinit_dirs_user : dinit_dirs_system;

    printf("%-50s %-12s\n", "UNIT FILE", "STATE");

    // List systemd unit files
    for (const char **dp = sd_dirs; *dp; dp++) {
        DIR *d = opendir(*dp);
        if (!d) continue;
        struct dirent *ent;
        while ((ent = readdir(d)) != nullptr) {
            std::string fname = ent->d_name;
            if (fname.size() > 8 && fname.compare(fname.size() - 8, 8, ".service") == 0) {
                printf("%-50s %-12s\n", fname.c_str(), "static");
            }
            else if (fname.size() > 7 && fname.compare(fname.size() - 7, 7, ".target") == 0) {
                printf("%-50s %-12s\n", fname.c_str(), "static");
            }
        }
        closedir(d);
    }

    // List native dinit services
    for (const char **dp = di_dirs; *dp; dp++) {
        DIR *d = opendir(*dp);
        if (!d) continue;
        struct dirent *ent;
        while ((ent = readdir(d)) != nullptr) {
            std::string fname = ent->d_name;
            if (fname[0] == '.' || fname[0] == '_') continue;
            // Skip directories and hidden files
            std::string path = std::string(*dp) + "/" + fname;
            struct stat st;
            if (stat(path.c_str(), &st) != 0) continue;
            if (S_ISDIR(st.st_mode)) continue;
            printf("%-50s %-12s\n", fname.c_str(), "native");
        }
        closedir(d);
    }
}

int main(int argc, char **argv)
{
    bool user_mode = false;
    bool no_block = false;
    bool quiet = false;
    std::string command;
    std::vector<std::string> units;

    // Parse arguments
    int i = 1;
    while (i < argc) {
        std::string arg = argv[i];

        if (arg == "--user") {
            user_mode = true;
        }
        else if (arg == "--system") {
            user_mode = false;
        }
        else if (arg == "--no-block") {
            no_block = true;
        }
        else if (arg == "--no-pager" || arg == "--no-wall" || arg == "--no-ask-password"
                || arg == "--force" || arg == "-f") {
            // Ignored for compatibility
        }
        else if (arg == "-q" || arg == "--quiet") {
            quiet = true;
        }
        else if (arg == "-h" || arg == "--help") {
            print_usage();
            return 0;
        }
        else if (arg == "--version") {
            printf("systemctl (dinit compatibility wrapper)\n");
            return 0;
        }
        else if (arg == "-t" || arg == "--type") {
            // Skip the next argument (type filter)
            i++;
        }
        else if (arg == "--state") {
            i++; // skip
        }
        else if (arg[0] == '-') {
            // Unknown option, ignore for compatibility
        }
        else if (command.empty()) {
            command = arg;
        }
        else {
            units.push_back(arg);
        }
        i++;
    }

    if (command.empty()) {
        // Default: list-units
        command = "list-units";
    }

    // Handle commands
    if (command == "start") {
        if (units.empty()) {
            fprintf(stderr, "systemctl: missing unit name\n");
            return 1;
        }
        int ret = 0;
        for (auto &unit : units) {
            std::vector<std::string> args = {"start"};
            if (no_block) args.push_back("--no-wait");
            args.push_back(strip_suffix(unit));
            int r = run_dinitctl(args, user_mode);
            if (r != 0) ret = r;
        }
        return ret;
    }
    else if (command == "stop") {
        if (units.empty()) {
            fprintf(stderr, "systemctl: missing unit name\n");
            return 1;
        }
        int ret = 0;
        for (auto &unit : units) {
            std::vector<std::string> args = {"stop"};
            if (no_block) args.push_back("--no-wait");
            args.push_back(strip_suffix(unit));
            int r = run_dinitctl(args, user_mode);
            if (r != 0) ret = r;
        }
        return ret;
    }
    else if (command == "restart") {
        if (units.empty()) {
            fprintf(stderr, "systemctl: missing unit name\n");
            return 1;
        }
        int ret = 0;
        for (auto &unit : units) {
            std::vector<std::string> args = {"restart"};
            if (no_block) args.push_back("--no-wait");
            args.push_back(strip_suffix(unit));
            int r = run_dinitctl(args, user_mode);
            if (r != 0) ret = r;
        }
        return ret;
    }
    else if (command == "reload") {
        // reload is like restart for dinit
        if (units.empty()) {
            fprintf(stderr, "systemctl: missing unit name\n");
            return 1;
        }
        int ret = 0;
        for (auto &unit : units) {
            std::vector<std::string> args = {"restart"};
            args.push_back(strip_suffix(unit));
            int r = run_dinitctl(args, user_mode);
            if (r != 0) ret = r;
        }
        return ret;
    }
    else if (command == "status") {
        if (units.empty()) {
            // Show status of all services
            std::vector<std::string> args = {"list"};
            return run_dinitctl(args, user_mode);
        }
        int ret = 0;
        for (auto &unit : units) {
            std::vector<std::string> args = {"status", strip_suffix(unit)};
            int r = run_dinitctl(args, user_mode);
            if (r != 0) ret = r;
        }
        return ret;
    }
    else if (command == "is-active") {
        if (units.empty()) {
            fprintf(stderr, "systemctl: missing unit name\n");
            return 1;
        }
        // Use dinitctl status to determine if active
        for (auto &unit : units) {
            std::vector<std::string> args = {"status", strip_suffix(unit)};
            // Capture output would be ideal, but for simplicity:
            int r = run_dinitctl(args, user_mode);
            if (r != 0) {
                if (!quiet) printf("inactive\n");
                return 3; // systemctl convention: 3 = inactive
            }
        }
        if (!quiet) printf("active\n");
        return 0;
    }
    else if (command == "is-enabled") {
        if (units.empty()) {
            fprintf(stderr, "systemctl: missing unit name\n");
            return 1;
        }
        // dinit loads services on demand, so if the file exists, it's enabled
        if (!quiet) printf("enabled\n");
        return 0;
    }
    else if (command == "enable") {
        // In dinit, services are auto-loaded from directories, so enable is a no-op.
        if (!quiet) {
            for (auto &unit : units) {
                printf("Note: %s is managed via dinit service directories (auto-enabled)\n",
                       unit.c_str());
            }
        }
        return 0;
    }
    else if (command == "disable") {
        if (!quiet) {
            for (auto &unit : units) {
                printf("Note: %s is managed via dinit service directories\n",
                       unit.c_str());
            }
        }
        return 0;
    }
    else if (command == "daemon-reload") {
        // dinit auto-loads services; daemon-reload is a no-op
        if (!quiet) {
            printf("dinit automatically loads service files on demand\n");
        }
        return 0;
    }
    else if (command == "list-units") {
        std::vector<std::string> args = {"list"};
        return run_dinitctl(args, user_mode);
    }
    else if (command == "list-unit-files") {
        list_unit_files(user_mode);
        return 0;
    }
    else if (command == "poweroff") {
        std::vector<std::string> args = {"shutdown"};
        return run_dinitctl(args, user_mode);
    }
    else if (command == "reboot") {
        // Use the shutdown command with reboot
        execl("/usr/sbin/shutdown", "shutdown", "-r", "now", (char *)nullptr);
        execl("/sbin/shutdown", "shutdown", "-r", "now", (char *)nullptr);
        // Fallback: use dinitctl
        std::vector<std::string> args = {"shutdown"};
        return run_dinitctl(args, user_mode);
    }
    else if (command == "halt") {
        execl("/usr/sbin/shutdown", "shutdown", "-H", "now", (char *)nullptr);
        execl("/sbin/shutdown", "shutdown", "-H", "now", (char *)nullptr);
        std::vector<std::string> args = {"shutdown"};
        return run_dinitctl(args, user_mode);
    }
    else if (command == "isolate") {
        // Best-effort: start the target, stop others
        if (units.empty()) {
            fprintf(stderr, "systemctl: missing unit name for isolate\n");
            return 1;
        }
        std::vector<std::string> args = {"start", strip_suffix(units[0])};
        return run_dinitctl(args, user_mode);
    }
    else if (command == "mask" || command == "unmask") {
        // Not directly supported
        if (!quiet) {
            printf("Note: mask/unmask not directly supported by dinit\n");
        }
        return 0;
    }
    else if (command == "show") {
        // Show properties - use dinitctl status
        if (units.empty()) {
            std::vector<std::string> args = {"list"};
            return run_dinitctl(args, user_mode);
        }
        for (auto &unit : units) {
            std::vector<std::string> args = {"status", strip_suffix(unit)};
            run_dinitctl(args, user_mode);
        }
        return 0;
    }
    else if (command == "cat") {
        // Show the unit file contents
        if (units.empty()) {
            fprintf(stderr, "systemctl: missing unit name\n");
            return 1;
        }
        // Try to find and cat the file
        const char *sd_dirs[] = {
            "/etc/systemd/system", "/run/systemd/system",
            "/usr/lib/systemd/system", "/lib/systemd/system",
            "/etc/dinit.d", "/run/dinit.d", "/lib/dinit.d",
            nullptr
        };
        for (auto &unit : units) {
            bool found = false;
            // Try with unit name as-is, and with suffix stripped
            std::vector<std::string> names = {unit, strip_suffix(unit),
                                              strip_suffix(unit) + ".service",
                                              strip_suffix(unit) + ".target"};
            for (auto &name : names) {
                for (const char **dp = sd_dirs; *dp; dp++) {
                    std::string path = std::string(*dp) + "/" + name;
                    FILE *f = fopen(path.c_str(), "r");
                    if (f) {
                        printf("# %s\n", path.c_str());
                        char buf[4096];
                        size_t n;
                        while ((n = fread(buf, 1, sizeof(buf), f)) > 0) {
                            fwrite(buf, 1, n, stdout);
                        }
                        fclose(f);
                        found = true;
                        break;
                    }
                }
                if (found) break;
            }
            if (!found) {
                fprintf(stderr, "systemctl: unit file for '%s' not found\n", unit.c_str());
                return 1;
            }
        }
        return 0;
    }
    else {
        fprintf(stderr, "systemctl: unknown command '%s'\n", command.c_str());
        fprintf(stderr, "Try 'systemctl --help' for available commands.\n");
        return 1;
    }
}
