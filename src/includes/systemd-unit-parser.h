#ifndef SYSTEMD_UNIT_PARSER_H_INCLUDED
#define SYSTEMD_UNIT_PARSER_H_INCLUDED 1

// Parser for systemd .service and .target unit files.
// Translates systemd directives into dinit service settings.

#include <string>
#include <vector>
#include <map>
#include <fstream>

#include <service-constants.h>

// Represents a parsed systemd unit file with extracted settings
struct systemd_unit_info {
    // [Unit] section
    std::string description;
    std::vector<std::string> requires_list;  // Requires=
    std::vector<std::string> wants;         // Wants=
    std::vector<std::string> after;         // After=
    std::vector<std::string> before;        // Before=
    std::vector<std::string> conflicts;     // Conflicts=
    std::vector<std::string> binds_to;      // BindsTo=
    std::vector<std::string> part_of;       // PartOf=
    bool default_dependencies = true;       // DefaultDependencies=

    // [Service] section
    std::string type;           // Type= (simple, exec, forking, oneshot, notify, idle)
    std::string exec_start;     // ExecStart=
    std::string exec_stop;      // ExecStop=
    std::string exec_start_pre; // ExecStartPre= (only last one used)
    std::string exec_start_post;// ExecStartPost= (only last one used)
    std::string pid_file;       // PIDFile=
    std::string working_directory;   // WorkingDirectory=
    std::string user;           // User=
    std::string group;          // Group=
    std::string environment_file;    // EnvironmentFile=
    std::vector<std::pair<std::string,std::string>> environment; // Environment=
    std::string restart;        // Restart= (no, on-success, on-failure, on-abnormal, always, etc.)
    std::string kill_signal;    // KillSignal=
    std::string timeout_stop_sec;   // TimeoutStopSec=
    std::string timeout_start_sec;  // TimeoutStartSec=
    std::string restart_sec;    // RestartSec=
    bool remain_after_exit = false;  // RemainAfterExit=
    std::string bus_name;       // BusName=
    std::string notify_access;  // NotifyAccess=
    int nice = 0;               // Nice=
    bool nice_is_set = false;
    int oom_score_adjust = 0;   // OOMScoreAdjust=
    bool oom_score_adjust_is_set = false;
    std::string standard_output; // StandardOutput=
    std::string standard_error;  // StandardError=
    std::string syslog_identifier; // SyslogIdentifier=
    std::string kill_mode;      // KillMode=
    std::string limit_nofile;   // LimitNOFILE=
    std::string limit_core;     // LimitCORE=

    // [Install] section
    std::vector<std::string> wanted_by;  // WantedBy=
    std::vector<std::string> required_by; // RequiredBy=
    std::string also;           // Also=

    // What kind of unit file (.service or .target)
    enum unit_type_t { SERVICE, TARGET } unit_type = SERVICE;
};

// Parse a systemd unit file from a file descriptor. Returns true on success.
bool parse_systemd_unit(int fd, const std::string &filename, systemd_unit_info &info);

// Parse a systemd unit file from a path string. Returns true on success.
bool parse_systemd_unit_file(const std::string &path, systemd_unit_info &info);

// Determine the dinit service type from systemd unit info.
service_type_t systemd_to_dinit_type(const systemd_unit_info &info);

// Strip the .service or .target suffix from a unit name.
std::string strip_unit_suffix(const std::string &name);

// Check if a name looks like a systemd unit file name (ends with .service or .target).
bool is_systemd_unit_name(const std::string &name);

// Split a space-separated value string into individual tokens
std::vector<std::string> split_systemd_value(const std::string &value);

#endif // SYSTEMD_UNIT_PARSER_H_INCLUDED
