// systemd-unit-parser.cc - Parse systemd .service and .target unit files
// and translate them into dinit service settings.

#include <string>
#include <vector>
#include <map>
#include <cstring>
#include <cstdlib>
#include <algorithm>

#include <unistd.h>
#include <fcntl.h>

#include "systemd-unit-parser.h"
#include "dinit-iostream.h"

using std::string;
using std::vector;

// Trim leading and trailing whitespace from a string
static string trim(const string &s)
{
    auto start = s.find_first_not_of(" \t\r\n");
    if (start == string::npos) return "";
    auto end = s.find_last_not_of(" \t\r\n");
    return s.substr(start, end - start + 1);
}

// Split a space-separated value string into individual tokens
vector<string> split_systemd_value(const string &value)
{
    vector<string> result;
    string current;
    bool in_quotes = false;

    for (size_t i = 0; i < value.size(); i++) {
        char c = value[i];
        if (c == '"' || c == '\'') {
            in_quotes = !in_quotes;
        }
        else if ((c == ' ' || c == '\t') && !in_quotes) {
            if (!current.empty()) {
                result.push_back(current);
                current.clear();
            }
        }
        else {
            current += c;
        }
    }
    if (!current.empty()) {
        result.push_back(current);
    }
    return result;
}

// Strip the .service or .target suffix
string strip_unit_suffix(const string &name)
{
    if (name.size() > 8 && name.compare(name.size() - 8, 8, ".service") == 0) {
        return name.substr(0, name.size() - 8);
    }
    if (name.size() > 7 && name.compare(name.size() - 7, 7, ".target") == 0) {
        return name.substr(0, name.size() - 7);
    }
    return name;
}

bool is_systemd_unit_name(const string &name)
{
    if (name.size() > 8 && name.compare(name.size() - 8, 8, ".service") == 0) return true;
    if (name.size() > 7 && name.compare(name.size() - 7, 7, ".target") == 0) return true;
    return false;
}

// Parse a boolean value in systemd style
static bool parse_bool(const string &val)
{
    return (val == "yes" || val == "true" || val == "1" || val == "on");
}

// Strip a leading '-' from an ExecStart/ExecStop line (means ignore failure)
// Strip a leading '+' (means run with full privileges)
// Strip a leading '!' or '!!' (means different privilege handling)
// Strip a leading ':' (means don't apply exec-related settings)
static string strip_exec_prefixes(const string &cmd)
{
    size_t i = 0;
    while (i < cmd.size() && (cmd[i] == '-' || cmd[i] == '+' || cmd[i] == '!'
            || cmd[i] == ':' || cmd[i] == '@')) {
        i++;
    }
    return cmd.substr(i);
}

bool parse_systemd_unit(int fd, const string &filename, systemd_unit_info &info)
{
    // Determine unit type from filename
    if (filename.size() > 7 && filename.compare(filename.size() - 7, 7, ".target") == 0) {
        info.unit_type = systemd_unit_info::TARGET;
    }
    else {
        info.unit_type = systemd_unit_info::SERVICE;
    }

    // Read entire file
    string content;
    char buf[4096];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        content.append(buf, n);
    }
    if (n < 0) return false;

    // Parse INI-style file
    string current_section;
    size_t pos = 0;
    string prev_line;

    while (pos < content.size()) {
        // Find end of line
        size_t eol = content.find('\n', pos);
        if (eol == string::npos) eol = content.size();

        string line = content.substr(pos, eol - pos);
        pos = eol + 1;

        // Remove trailing \r
        if (!line.empty() && line.back() == '\r') {
            line.pop_back();
        }

        // Handle line continuations (trailing backslash)
        if (!line.empty() && line.back() == '\\') {
            prev_line += line.substr(0, line.size() - 1);
            continue;
        }
        if (!prev_line.empty()) {
            line = prev_line + line;
            prev_line.clear();
        }

        string trimmed = trim(line);

        // Skip empty lines and comments
        if (trimmed.empty() || trimmed[0] == '#' || trimmed[0] == ';') {
            continue;
        }

        // Section header
        if (trimmed[0] == '[' && trimmed.back() == ']') {
            current_section = trimmed.substr(1, trimmed.size() - 2);
            continue;
        }

        // Key=Value
        auto eq = trimmed.find('=');
        if (eq == string::npos) continue;

        string key = trim(trimmed.substr(0, eq));
        string value = trim(trimmed.substr(eq + 1));

        // Process by section
        if (current_section == "Unit") {
            if (key == "Description") {
                info.description = value;
            }
            else if (key == "Requires") {
                for (auto &v : split_systemd_value(value)) info.requires_list.push_back(v);
            }
            else if (key == "Wants") {
                for (auto &v : split_systemd_value(value)) info.wants.push_back(v);
            }
            else if (key == "After") {
                for (auto &v : split_systemd_value(value)) info.after.push_back(v);
            }
            else if (key == "Before") {
                for (auto &v : split_systemd_value(value)) info.before.push_back(v);
            }
            else if (key == "Conflicts") {
                for (auto &v : split_systemd_value(value)) info.conflicts.push_back(v);
            }
            else if (key == "BindsTo") {
                for (auto &v : split_systemd_value(value)) info.binds_to.push_back(v);
            }
            else if (key == "PartOf") {
                for (auto &v : split_systemd_value(value)) info.part_of.push_back(v);
            }
            else if (key == "DefaultDependencies") {
                info.default_dependencies = parse_bool(value);
            }
            // Silently ignore: Documentation, ConditionXxx, AssertXxx, OnFailure,
            // OnSuccess, PropagatesReloadTo, ReloadPropagatedFrom, JoinsNamespaceOf,
            // RequiresMountsFor, StopWhenUnneeded, RefuseManualStart, RefuseManualStop,
            // AllowIsolate, IgnoreOnIsolate, ConditionPathExists, etc.
        }
        else if (current_section == "Service") {
            if (key == "Type") {
                info.type = value;
            }
            else if (key == "ExecStart") {
                info.exec_start = strip_exec_prefixes(value);
            }
            else if (key == "ExecStop") {
                info.exec_stop = strip_exec_prefixes(value);
            }
            else if (key == "ExecStartPre") {
                info.exec_start_pre = strip_exec_prefixes(value);
            }
            else if (key == "ExecStartPost") {
                info.exec_start_post = strip_exec_prefixes(value);
            }
            else if (key == "PIDFile") {
                info.pid_file = value;
            }
            else if (key == "WorkingDirectory") {
                info.working_directory = value;
            }
            else if (key == "User") {
                info.user = value;
            }
            else if (key == "Group") {
                info.group = value;
            }
            else if (key == "EnvironmentFile") {
                // Strip leading '-' which means "ignore if missing"
                if (!value.empty() && value[0] == '-') {
                    info.environment_file = value.substr(1);
                }
                else {
                    info.environment_file = value;
                }
            }
            else if (key == "Environment") {
                // Environment="KEY=VALUE" or KEY=VALUE
                string v = value;
                // Remove surrounding quotes if present
                if (v.size() >= 2 && v.front() == '"' && v.back() == '"') {
                    v = v.substr(1, v.size() - 2);
                }
                auto eqp = v.find('=');
                if (eqp != string::npos) {
                    info.environment.push_back({v.substr(0, eqp), v.substr(eqp + 1)});
                }
            }
            else if (key == "Restart") {
                info.restart = value;
            }
            else if (key == "RemainAfterExit") {
                info.remain_after_exit = parse_bool(value);
            }
            else if (key == "KillSignal") {
                info.kill_signal = value;
            }
            else if (key == "KillMode") {
                info.kill_mode = value;
            }
            else if (key == "TimeoutStopSec") {
                info.timeout_stop_sec = value;
            }
            else if (key == "TimeoutStartSec") {
                info.timeout_start_sec = value;
            }
            else if (key == "TimeoutSec") {
                // Sets both
                info.timeout_stop_sec = value;
                info.timeout_start_sec = value;
            }
            else if (key == "RestartSec") {
                info.restart_sec = value;
            }
            else if (key == "BusName") {
                info.bus_name = value;
            }
            else if (key == "NotifyAccess") {
                info.notify_access = value;
            }
            else if (key == "Nice") {
                info.nice_is_set = true;
                info.nice = std::atoi(value.c_str());
            }
            else if (key == "OOMScoreAdjust") {
                info.oom_score_adjust_is_set = true;
                info.oom_score_adjust = std::atoi(value.c_str());
            }
            else if (key == "StandardOutput") {
                info.standard_output = value;
            }
            else if (key == "StandardError") {
                info.standard_error = value;
            }
            else if (key == "SyslogIdentifier") {
                info.syslog_identifier = value;
            }
            else if (key == "LimitNOFILE") {
                info.limit_nofile = value;
            }
            else if (key == "LimitCORE") {
                info.limit_core = value;
            }
            // Silently ignore other Service keys we can't map.
        }
        else if (current_section == "Install") {
            if (key == "WantedBy") {
                for (auto &v : split_systemd_value(value)) info.wanted_by.push_back(v);
            }
            else if (key == "RequiredBy") {
                for (auto &v : split_systemd_value(value)) info.required_by.push_back(v);
            }
            else if (key == "Also") {
                info.also = value;
            }
        }
        // Silently ignore unknown sections (Timer, Socket, Mount, Path, etc.)
    }

    return true;
}

bool parse_systemd_unit_file(const string &path, systemd_unit_info &info)
{
    int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd == -1) return false;
    bool result = parse_systemd_unit(fd, path, info);
    close(fd);
    return result;
}

service_type_t systemd_to_dinit_type(const systemd_unit_info &info)
{
    if (info.unit_type == systemd_unit_info::TARGET) {
        // Targets map to internal services (grouping units)
        return service_type_t::INTERNAL;
    }

    // Map systemd Type= to dinit types
    if (info.type == "forking") {
        return service_type_t::BGPROCESS;
    }
    else if (info.type == "oneshot") {
        return service_type_t::SCRIPTED;
    }
    else if (info.type == "notify") {
        return service_type_t::PROCESS;
    }
    else if (info.type == "dbus") {
        return service_type_t::PROCESS;
    }
    else if (info.type == "idle") {
        return service_type_t::PROCESS;
    }
    // "simple", "exec", or empty -> PROCESS if there's a command, INTERNAL otherwise
    if (info.exec_start.empty()) {
        // oneshot with RemainAfterExit and no ExecStart is valid in systemd
        if (info.remain_after_exit) {
            return service_type_t::INTERNAL;
        }
        return service_type_t::INTERNAL;
    }
    return service_type_t::PROCESS;
}
