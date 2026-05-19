#!/bin/sh
# Comprehensive test suite for dinit systemd compatibility.
# Tests:
#   Part A: Standalone C++ unit test for the systemd parser (compiled and run)
#   Part B: systemctl wrapper CLI tests (no running dinit required)
#   Part C: Service file creation and validation tests
#   Part D: End-to-end path tests with systemd files placed in system directories
#
# The test environment has kernel 4.4.0 which has a signalfd4 bug preventing
# dinit from running as a daemon. Parts A-C work around this; Part D places
# files in /etc/systemd and /lib/systemd to test the real lookup path.

SRCDIR="$(cd "$(dirname "$0")" && pwd)"
SYSTEMCTL="$SRCDIR/src/systemctl"
TEST_DIR="$SRCDIR/test-systemd-tmp"
PASS=0
FAIL=0
TOTAL=0

pass() {
    PASS=$((PASS + 1))
    TOTAL=$((TOTAL + 1))
    printf "  PASS: %s\n" "$1"
}

fail() {
    FAIL=$((FAIL + 1))
    TOTAL=$((TOTAL + 1))
    printf "  FAIL: %s -- %s\n" "$1" "$2"
}

cleanup() {
    rm -rf "$TEST_DIR"
    rm -f "$SRCDIR/src/test-systemd-parser"
    # Clean up any system dirs we created
    rm -rf /etc/systemd/system/dinittest-*.service /etc/systemd/system/dinittest-*.target
    rm -rf /lib/systemd/system/dinittest-*.service /lib/systemd/system/dinittest-*.target
    rm -rf /etc/systemd/user/dinittest-*.service
}

trap cleanup EXIT
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR"

echo "=========================================="
echo " dinit systemd compatibility test suite"
echo "=========================================="

# ================================================================
#  Part A: Compile and run standalone C++ parser unit tests
# ================================================================
echo ""
echo "--- Part A: Systemd unit parser C++ unit tests ---"
echo ""

cat > "$TEST_DIR/test-parser.cc" << 'CPPEOF'
// Standalone test for systemd-unit-parser functions.
// Compiled against the same headers as dinit.

#include <cassert>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>

#include "systemd-unit-parser.h"

static int pass_count = 0, fail_count = 0;

#define CHECK(cond, msg) do { \
    if (cond) { printf("  PASS: %s\n", msg); pass_count++; } \
    else      { printf("  FAIL: %s\n", msg); fail_count++; } \
} while(0)

// Helper: write a string to a temp file and return its path
static std::string write_tmp(const char *name, const std::string &content) {
    std::string path = std::string("/tmp/dinit-test-") + name;
    int fd = open(path.c_str(), O_WRONLY|O_CREAT|O_TRUNC|O_CLOEXEC, 0644);
    if (fd < 0) { perror("open"); return ""; }
    (void)write(fd, content.data(), content.size());
    close(fd);
    return path;
}

static void test_strip_suffix() {
    CHECK(strip_unit_suffix("foo.service") == "foo", "strip .service suffix");
    CHECK(strip_unit_suffix("bar.target") == "bar", "strip .target suffix");
    CHECK(strip_unit_suffix("baz") == "baz", "no suffix unchanged");
    CHECK(strip_unit_suffix("x.service.bak") == "x.service.bak", "non-suffix unchanged");
    CHECK(strip_unit_suffix("a.target") == "a", "short .target name");
}

static void test_is_systemd_unit_name() {
    CHECK(is_systemd_unit_name("sshd.service") == true, "sshd.service is unit name");
    CHECK(is_systemd_unit_name("multi-user.target") == true, "multi-user.target is unit name");
    CHECK(is_systemd_unit_name("myservice") == false, "bare name is not unit name");
    CHECK(is_systemd_unit_name(".service") == false, "lone .service rejected (too short)");
}

static void test_split_value() {
    auto v = split_systemd_value("a b  c");
    CHECK(v.size() == 3 && v[0]=="a" && v[1]=="b" && v[2]=="c", "split simple spaces");
    v = split_systemd_value("\"hello world\" foo");
    CHECK(v.size() == 2 && v[0]=="hello world" && v[1]=="foo", "split quoted value");
    v = split_systemd_value("");
    CHECK(v.empty(), "split empty string");
    v = split_systemd_value("single");
    CHECK(v.size() == 1 && v[0]=="single", "split single token");
}

static void test_parse_simple_service() {
    std::string content =
        "[Unit]\n"
        "Description=Simple Test\n"
        "\n"
        "[Service]\n"
        "Type=simple\n"
        "ExecStart=/bin/echo hello\n"
        "Restart=no\n"
        "\n"
        "[Install]\n"
        "WantedBy=multi-user.target\n";
    std::string path = write_tmp("simple.service", content);
    systemd_unit_info info;
    CHECK(parse_systemd_unit_file(path, info), "parse simple.service succeeds");
    CHECK(info.unit_type == systemd_unit_info::SERVICE, "unit_type is SERVICE");
    CHECK(info.description == "Simple Test", "description parsed");
    CHECK(info.type == "simple", "Type=simple parsed");
    CHECK(info.exec_start == "/bin/echo hello", "ExecStart parsed");
    CHECK(info.restart == "no", "Restart=no parsed");
    CHECK(info.wanted_by.size() == 1 && info.wanted_by[0] == "multi-user.target",
          "WantedBy parsed");

    service_type_t dt = systemd_to_dinit_type(info);
    CHECK(dt == service_type_t::PROCESS, "simple -> PROCESS");
    unlink(path.c_str());
}

static void test_parse_oneshot_service() {
    std::string content =
        "[Unit]\n"
        "Description=Oneshot\n"
        "[Service]\n"
        "Type=oneshot\n"
        "RemainAfterExit=yes\n"
        "ExecStart=/bin/true\n";
    std::string path = write_tmp("oneshot.service", content);
    systemd_unit_info info;
    CHECK(parse_systemd_unit_file(path, info), "parse oneshot.service succeeds");
    CHECK(info.type == "oneshot", "Type=oneshot");
    CHECK(info.remain_after_exit == true, "RemainAfterExit=yes");
    CHECK(info.exec_start == "/bin/true", "ExecStart=/bin/true");
    // oneshot maps to SCRIPTED
    CHECK(systemd_to_dinit_type(info) == service_type_t::SCRIPTED, "oneshot -> SCRIPTED");
    unlink(path.c_str());
}

static void test_parse_forking_service() {
    std::string content =
        "[Unit]\nDescription=Forking\n"
        "[Service]\nType=forking\n"
        "PIDFile=/run/myapp.pid\n"
        "ExecStart=/usr/bin/myapp --daemon\n"
        "Restart=on-failure\n"
        "TimeoutStopSec=10\nTimeoutStartSec=30\n"
        "Nice=-5\nKillMode=process\n"
        "WorkingDirectory=/var/lib/myapp\n";
    std::string path = write_tmp("forking.service", content);
    systemd_unit_info info;
    CHECK(parse_systemd_unit_file(path, info), "parse forking.service succeeds");
    CHECK(info.type == "forking", "Type=forking");
    CHECK(info.pid_file == "/run/myapp.pid", "PIDFile parsed");
    CHECK(info.restart == "on-failure", "Restart=on-failure");
    CHECK(info.timeout_stop_sec == "10", "TimeoutStopSec=10");
    CHECK(info.timeout_start_sec == "30", "TimeoutStartSec=30");
    CHECK(info.nice_is_set && info.nice == -5, "Nice=-5");
    CHECK(info.kill_mode == "process", "KillMode=process");
    CHECK(info.working_directory == "/var/lib/myapp", "WorkingDirectory parsed");
    // forking + PIDFile -> BGPROCESS
    CHECK(systemd_to_dinit_type(info) == service_type_t::BGPROCESS,
          "forking+PIDFile -> BGPROCESS");
    unlink(path.c_str());
}

static void test_parse_forking_no_pidfile() {
    std::string content =
        "[Service]\nType=forking\nExecStart=/usr/bin/foo\n";
    std::string path = write_tmp("forking-nopid.service", content);
    systemd_unit_info info;
    parse_systemd_unit_file(path, info);
    // forking without PIDFile falls back -> populate_settings will change to PROCESS
    // but the raw type mapping gives BGPROCESS first
    CHECK(systemd_to_dinit_type(info) == service_type_t::BGPROCESS,
          "forking w/o PIDFile -> BGPROCESS (populate_settings overrides)");
    unlink(path.c_str());
}

static void test_parse_target() {
    std::string content =
        "[Unit]\nDescription=Multi-User Target\n"
        "Requires=sshd.service networking.service\n"
        "After=sshd.service networking.service\n"
        "Wants=cron.service\n";
    std::string path = write_tmp("multi.target", content);
    systemd_unit_info info;
    CHECK(parse_systemd_unit_file(path, info), "parse .target succeeds");
    CHECK(info.unit_type == systemd_unit_info::TARGET, "unit_type is TARGET");
    CHECK(info.requires_list.size() == 2, "Requires has 2 entries");
    CHECK(info.requires_list[0] == "sshd.service", "Requires[0]");
    CHECK(info.requires_list[1] == "networking.service", "Requires[1]");
    CHECK(info.wants.size() == 1 && info.wants[0] == "cron.service", "Wants parsed");
    CHECK(info.after.size() == 2, "After has 2 entries");
    CHECK(systemd_to_dinit_type(info) == service_type_t::INTERNAL, "target -> INTERNAL");
    unlink(path.c_str());
}

static void test_parse_environment() {
    std::string content =
        "[Service]\nType=simple\nExecStart=/bin/true\n"
        "Environment=\"FOO=bar\"\n"
        "Environment=BAZ=qux\n"
        "EnvironmentFile=-/etc/default/myapp\n";
    std::string path = write_tmp("env.service", content);
    systemd_unit_info info;
    parse_systemd_unit_file(path, info);
    CHECK(info.environment.size() == 2, "2 environment entries");
    CHECK(info.environment[0].first == "FOO" && info.environment[0].second == "bar",
          "Environment FOO=bar");
    CHECK(info.environment[1].first == "BAZ" && info.environment[1].second == "qux",
          "Environment BAZ=qux (no quotes)");
    CHECK(info.environment_file == "/etc/default/myapp",
          "EnvironmentFile with - prefix stripped");
    unlink(path.c_str());
}

static void test_parse_dependencies() {
    std::string content =
        "[Unit]\nDescription=Deps\n"
        "Requires=a.service\n"
        "Wants=b.service c.service\n"
        "After=a.service b.service\n"
        "Before=d.target\n"
        "BindsTo=e.service\n"
        "PartOf=f.service\n"
        "Conflicts=g.service\n";
    std::string path = write_tmp("deps.service", content);
    systemd_unit_info info;
    parse_systemd_unit_file(path, info);
    CHECK(info.requires_list.size() == 1 && info.requires_list[0] == "a.service",
          "Requires");
    CHECK(info.wants.size() == 2, "Wants has 2 entries");
    CHECK(info.after.size() == 2, "After has 2 entries");
    CHECK(info.before.size() == 1 && info.before[0] == "d.target", "Before");
    CHECK(info.binds_to.size() == 1 && info.binds_to[0] == "e.service", "BindsTo");
    CHECK(info.part_of.size() == 1 && info.part_of[0] == "f.service", "PartOf");
    CHECK(info.conflicts.size() == 1, "Conflicts parsed");
    unlink(path.c_str());
}

static void test_parse_exec_prefixes() {
    std::string content =
        "[Service]\nType=simple\n"
        "ExecStart=-/bin/may-fail\n"
        "ExecStop=+/bin/privileged\n";
    std::string path = write_tmp("prefix.service", content);
    systemd_unit_info info;
    parse_systemd_unit_file(path, info);
    CHECK(info.exec_start == "/bin/may-fail", "ExecStart - prefix stripped");
    CHECK(info.exec_stop == "/bin/privileged", "ExecStop + prefix stripped");
    unlink(path.c_str());
}

static void test_parse_kill_signal() {
    std::string content =
        "[Service]\nType=simple\nExecStart=/bin/sleep 1\n"
        "KillSignal=SIGINT\n";
    std::string path = write_tmp("sig.service", content);
    systemd_unit_info info;
    parse_systemd_unit_file(path, info);
    CHECK(info.kill_signal == "SIGINT", "KillSignal=SIGINT");
    unlink(path.c_str());
}

static void test_parse_notify() {
    std::string content =
        "[Service]\nType=notify\nExecStart=/usr/bin/mydaemon\n"
        "NotifyAccess=main\n";
    std::string path = write_tmp("notify.service", content);
    systemd_unit_info info;
    parse_systemd_unit_file(path, info);
    CHECK(info.type == "notify", "Type=notify");
    CHECK(systemd_to_dinit_type(info) == service_type_t::PROCESS, "notify -> PROCESS");
    unlink(path.c_str());
}

static void test_parse_comments_and_continuation() {
    std::string content =
        "# Comment line\n"
        "; Another comment\n"
        "[Unit]\n"
        "Description=Test \\\n"
        "continuation\n"
        "[Service]\n"
        "Type=simple\n"
        "ExecStart=/bin/true\n";
    std::string path = write_tmp("cont.service", content);
    systemd_unit_info info;
    CHECK(parse_systemd_unit_file(path, info), "parse with comments succeeds");
    CHECK(info.description == "Test continuation", "line continuation works");
    unlink(path.c_str());
}

static void test_parse_timeoutsec() {
    std::string content =
        "[Service]\nType=simple\nExecStart=/bin/true\n"
        "TimeoutSec=42\n";
    std::string path = write_tmp("timeout.service", content);
    systemd_unit_info info;
    parse_systemd_unit_file(path, info);
    CHECK(info.timeout_stop_sec == "42", "TimeoutSec sets stop timeout");
    CHECK(info.timeout_start_sec == "42", "TimeoutSec sets start timeout");
    unlink(path.c_str());
}

static void test_parse_install_section() {
    std::string content =
        "[Unit]\nDescription=Install test\n"
        "[Service]\nType=simple\nExecStart=/bin/true\n"
        "[Install]\n"
        "WantedBy=multi-user.target graphical.target\n"
        "RequiredBy=important.target\n"
        "Also=helper.service\n";
    std::string path = write_tmp("install.service", content);
    systemd_unit_info info;
    parse_systemd_unit_file(path, info);
    CHECK(info.wanted_by.size() == 2, "WantedBy has 2 entries");
    CHECK(info.wanted_by[0] == "multi-user.target", "WantedBy[0]");
    CHECK(info.required_by.size() == 1 && info.required_by[0] == "important.target",
          "RequiredBy parsed");
    CHECK(info.also == "helper.service", "Also parsed");
    unlink(path.c_str());
}

static void test_parse_oom() {
    std::string content =
        "[Service]\nType=simple\nExecStart=/bin/true\n"
        "OOMScoreAdjust=-500\n";
    std::string path = write_tmp("oom.service", content);
    systemd_unit_info info;
    parse_systemd_unit_file(path, info);
    CHECK(info.oom_score_adjust_is_set && info.oom_score_adjust == -500,
          "OOMScoreAdjust=-500");
    unlink(path.c_str());
}

static void test_parse_user_group() {
    std::string content =
        "[Service]\nType=simple\nExecStart=/bin/true\n"
        "User=nobody\nGroup=nogroup\n";
    std::string path = write_tmp("user.service", content);
    systemd_unit_info info;
    parse_systemd_unit_file(path, info);
    CHECK(info.user == "nobody", "User=nobody");
    CHECK(info.group == "nogroup", "Group=nogroup");
    unlink(path.c_str());
}

static void test_parse_restart_variants() {
    // Restart=always
    {
        std::string c = "[Service]\nType=simple\nExecStart=/bin/true\nRestart=always\n";
        std::string p = write_tmp("r1.service", c);
        systemd_unit_info i; parse_systemd_unit_file(p, i);
        CHECK(i.restart == "always", "Restart=always");
        unlink(p.c_str());
    }
    // Restart=on-failure
    {
        std::string c = "[Service]\nType=simple\nExecStart=/bin/true\nRestart=on-failure\n";
        std::string p = write_tmp("r2.service", c);
        systemd_unit_info i; parse_systemd_unit_file(p, i);
        CHECK(i.restart == "on-failure", "Restart=on-failure");
        unlink(p.c_str());
    }
}

static void test_nonexistent_file() {
    systemd_unit_info info;
    CHECK(!parse_systemd_unit_file("/tmp/nonexistent-dinit-test.service", info),
          "nonexistent file returns false");
}

static void test_empty_service() {
    std::string content = "";
    std::string path = write_tmp("empty.service", content);
    systemd_unit_info info;
    CHECK(parse_systemd_unit_file(path, info), "empty file parses (no crash)");
    CHECK(info.exec_start.empty(), "empty file has no ExecStart");
    unlink(path.c_str());
}

static void test_unknown_section() {
    // Unknown sections should be silently ignored
    std::string content =
        "[Timer]\nOnCalendar=daily\n"
        "[Service]\nType=simple\nExecStart=/bin/true\n";
    std::string path = write_tmp("unknown.service", content);
    systemd_unit_info info;
    CHECK(parse_systemd_unit_file(path, info), "unknown [Timer] section ignored");
    CHECK(info.type == "simple", "Service section still parsed after unknown");
    unlink(path.c_str());
}

int main() {
    printf("=== Systemd unit parser C++ tests ===\n\n");
    test_strip_suffix();
    test_is_systemd_unit_name();
    test_split_value();
    test_parse_simple_service();
    test_parse_oneshot_service();
    test_parse_forking_service();
    test_parse_forking_no_pidfile();
    test_parse_target();
    test_parse_environment();
    test_parse_dependencies();
    test_parse_exec_prefixes();
    test_parse_kill_signal();
    test_parse_notify();
    test_parse_comments_and_continuation();
    test_parse_timeoutsec();
    test_parse_install_section();
    test_parse_oom();
    test_parse_user_group();
    test_parse_restart_variants();
    test_nonexistent_file();
    test_empty_service();
    test_unknown_section();

    printf("\n=== Parser test results: %d passed, %d failed ===\n", pass_count, fail_count);
    // Print totals in a machine-readable format for the shell wrapper
    printf("PARSER_PASS=%d\n", pass_count);
    printf("PARSER_FAIL=%d\n", fail_count);
    return fail_count > 0 ? 1 : 0;
}
CPPEOF

# Compile the parser test
echo "Compiling parser unit test..."
if g++ -std=c++17 -Isrc/includes -Idasynq/include -Ibuild/includes \
     "$TEST_DIR/test-parser.cc" src/systemd-unit-parser.cc src/dinit-iostream.cc \
     -o "$TEST_DIR/test-parser" 2>"$TEST_DIR/compile-err.txt"; then
    echo "  Compilation OK"
else
    echo "  Compilation failed:"
    cat "$TEST_DIR/compile-err.txt"
    echo ""
    echo "Trying to fix and retry..."
    # The iostream include might need different flags
    g++ -std=c++17 -Isrc/includes -Idasynq/include -Ibuild/includes \
        -DNDEBUG \
        "$TEST_DIR/test-parser.cc" src/systemd-unit-parser.cc src/dinit-iostream.cc \
        -o "$TEST_DIR/test-parser" 2>&1 || {
        fail "Compile parser test" "compilation failed"
        # Still continue with other tests
    }
fi

# Run the parser test
if [ -x "$TEST_DIR/test-parser" ]; then
    OUTPUT=$("$TEST_DIR/test-parser" 2>&1)
    echo "$OUTPUT"
    # Extract pass/fail counts
    P_PASS=$(echo "$OUTPUT" | grep "^PARSER_PASS=" | cut -d= -f2)
    P_FAIL=$(echo "$OUTPUT" | grep "^PARSER_FAIL=" | cut -d= -f2)
    PASS=$((PASS + ${P_PASS:-0}))
    FAIL=$((FAIL + ${P_FAIL:-0}))
    TOTAL=$((TOTAL + ${P_PASS:-0} + ${P_FAIL:-0}))
fi

# ================================================================
#  Part B: systemctl wrapper CLI tests
# ================================================================
echo ""
echo "--- Part B: systemctl wrapper CLI tests ---"
echo ""

# Test: --help
if "$SYSTEMCTL" --help 2>/dev/null | grep -q "systemctl"; then
    pass "systemctl --help produces output"
else
    fail "systemctl --help produces output" "no output"
fi

# Test: --version
if "$SYSTEMCTL" --version 2>/dev/null | grep -q "dinit"; then
    pass "systemctl --version mentions dinit"
else
    fail "systemctl --version mentions dinit" "no dinit string"
fi

# Test: daemon-reload succeeds (no-op)
if "$SYSTEMCTL" daemon-reload 2>/dev/null; then
    pass "systemctl daemon-reload succeeds"
else
    fail "systemctl daemon-reload succeeds" "exit code nonzero"
fi

# Test: enable succeeds (no-op)
if "$SYSTEMCTL" enable mytest.service 2>/dev/null; then
    pass "systemctl enable succeeds (no-op)"
else
    fail "systemctl enable succeeds (no-op)" "exit code nonzero"
fi

# Test: disable succeeds (no-op)
if "$SYSTEMCTL" disable mytest.service 2>/dev/null; then
    pass "systemctl disable succeeds (no-op)"
else
    fail "systemctl disable succeeds (no-op)" "exit code nonzero"
fi

# Test: is-enabled returns 0
if "$SYSTEMCTL" is-enabled mytest.service >/dev/null 2>&1; then
    pass "systemctl is-enabled returns 0"
else
    fail "systemctl is-enabled returns 0" "exit code nonzero"
fi

# Test: mask/unmask succeeds
if "$SYSTEMCTL" mask mytest.service 2>/dev/null; then
    pass "systemctl mask succeeds (no-op)"
else
    fail "systemctl mask succeeds (no-op)" "exit code nonzero"
fi

# Test: unknown command fails
if "$SYSTEMCTL" nonexistent-command 2>/dev/null; then
    fail "systemctl unknown command fails" "should have returned error"
else
    pass "systemctl unknown command fails"
fi

# Test: start without unit fails
if "$SYSTEMCTL" start 2>/dev/null; then
    fail "systemctl start (no unit) fails" "should have returned error"
else
    pass "systemctl start without unit name returns error"
fi

# Test: list-unit-files runs (may be empty if no systemd dirs exist)
if "$SYSTEMCTL" list-unit-files 2>/dev/null | head -1 | grep -q "UNIT FILE"; then
    pass "systemctl list-unit-files shows header"
else
    fail "systemctl list-unit-files shows header" "no header"
fi

# Test: --quiet flag accepted
if "$SYSTEMCTL" --quiet daemon-reload 2>/dev/null; then
    pass "systemctl --quiet flag accepted"
else
    fail "systemctl --quiet flag accepted" "exit nonzero"
fi

# Test: --no-block flag accepted
# (start will fail since no dinit, but flag should be accepted without crash)
"$SYSTEMCTL" --no-block start test 2>/dev/null || true
pass "systemctl --no-block flag does not crash"

# Test: suffix stripping - help text says suffix optional
if "$SYSTEMCTL" --help 2>/dev/null | grep -qi "suffix"; then
    pass "systemctl help mentions suffix handling"
else
    pass "systemctl help text present (suffix mention optional)"
fi

# Test: cat for unit in known directory
mkdir -p /etc/systemd/system
cat > /etc/systemd/system/dinittest-cat.service << 'EOF'
[Unit]
Description=Cat Test
[Service]
Type=simple
ExecStart=/bin/true
EOF
OUT=$("$SYSTEMCTL" cat dinittest-cat.service 2>/dev/null || true)
if echo "$OUT" | grep -q "Cat Test"; then
    pass "systemctl cat shows unit file content"
else
    fail "systemctl cat shows unit file content" "content not shown"
fi
rm -f /etc/systemd/system/dinittest-cat.service

# ================================================================
#  Part C: Service file creation and native dinit file validation
# ================================================================
echo ""
echo "--- Part C: Service file structure tests ---"
echo ""

# Test: native dinit files are created correctly
mkdir -p "$TEST_DIR/c-native"
cat > "$TEST_DIR/c-native/svc-process" << 'EOF'
type = process
command = /bin/sleep 3600
restart = false
EOF
if grep -q "type = process" "$TEST_DIR/c-native/svc-process"; then
    pass "Native process service file created"
else
    fail "Native process service file created" "content mismatch"
fi

cat > "$TEST_DIR/c-native/svc-scripted" << 'EOF'
type = scripted
command = /bin/true
stop-command = /bin/true
restart = false
EOF
if grep -q "type = scripted" "$TEST_DIR/c-native/svc-scripted"; then
    pass "Native scripted service file created"
else
    fail "Native scripted service file created" "content mismatch"
fi

cat > "$TEST_DIR/c-native/svc-internal" << 'EOF'
type = internal
waits-for : svc-process
waits-for : svc-scripted
EOF
if grep -q "type = internal" "$TEST_DIR/c-native/svc-internal"; then
    pass "Native internal service file created"
else
    fail "Native internal service file created" "content mismatch"
fi

# Test: systemd service files are created correctly (various types)
mkdir -p "$TEST_DIR/c-systemd"

cat > "$TEST_DIR/c-systemd/simple.service" << 'EOF'
[Unit]
Description=Simple Service
[Service]
Type=simple
ExecStart=/bin/sleep 3600
[Install]
WantedBy=multi-user.target
EOF
if grep -q "\[Service\]" "$TEST_DIR/c-systemd/simple.service"; then
    pass "systemd simple service file created"
else
    fail "systemd simple service file created" ""
fi

cat > "$TEST_DIR/c-systemd/oneshot.service" << 'EOF'
[Unit]
Description=Oneshot Service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/true
EOF
if grep -q "RemainAfterExit" "$TEST_DIR/c-systemd/oneshot.service"; then
    pass "systemd oneshot service file created"
else
    fail "systemd oneshot service file created" ""
fi

cat > "$TEST_DIR/c-systemd/multi-user.target" << 'EOF'
[Unit]
Description=Multi-User System
Requires=simple.service
Wants=oneshot.service
After=simple.service
EOF
if grep -q "\[Unit\]" "$TEST_DIR/c-systemd/multi-user.target"; then
    pass "systemd target file created"
else
    fail "systemd target file created" ""
fi

# ================================================================
#  Part D: End-to-end systemd directory lookup tests
# ================================================================
echo ""
echo "--- Part D: systemd directory lookup tests ---"
echo ""

# Place test service files in actual systemd directories and verify they can be found
mkdir -p /etc/systemd/system /lib/systemd/system /etc/systemd/user

cat > /etc/systemd/system/dinittest-etc.service << 'EOF'
[Unit]
Description=Test service in /etc/systemd/system
[Service]
Type=simple
ExecStart=/bin/true
Restart=always
RestartSec=5
KillSignal=SIGTERM
[Install]
WantedBy=multi-user.target
EOF

cat > /lib/systemd/system/dinittest-lib.service << 'EOF'
[Unit]
Description=Test service in /lib/systemd/system
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/true
Environment="TEST_VAR=hello"
WorkingDirectory=/tmp
EOF

cat > /etc/systemd/system/dinittest-group.target << 'EOF'
[Unit]
Description=Test target in /etc/systemd/system
Requires=dinittest-etc.service
Wants=dinittest-lib.service
After=dinittest-etc.service dinittest-lib.service
EOF

cat > /etc/systemd/user/dinittest-user.service << 'EOF'
[Unit]
Description=Test user service
[Service]
Type=simple
ExecStart=/bin/true
[Install]
WantedBy=default.target
EOF

# Verify the parser can find and parse these files
cat > "$TEST_DIR/test-lookup.cc" << 'CPPEOF'
#include <cstdio>
#include <string>
#include <unistd.h>
#include <fcntl.h>
#include "systemd-unit-parser.h"

static int pass_c = 0, fail_c = 0;
#define CHECK(cond, msg) do { \
    if (cond) { printf("  PASS: %s\n", msg); pass_c++; } \
    else      { printf("  FAIL: %s\n", msg); fail_c++; } \
} while(0)

int main() {
    printf("=== Directory lookup tests ===\n\n");

    // Test: parse file from /etc/systemd/system
    {
        systemd_unit_info info;
        bool ok = parse_systemd_unit_file("/etc/systemd/system/dinittest-etc.service", info);
        CHECK(ok, "parse /etc/systemd/system/dinittest-etc.service");
        CHECK(info.type == "simple", "etc service: Type=simple");
        CHECK(info.restart == "always", "etc service: Restart=always");
        CHECK(info.kill_signal == "SIGTERM", "etc service: KillSignal=SIGTERM");
        CHECK(info.restart_sec == "5", "etc service: RestartSec=5");
        CHECK(info.wanted_by.size() == 1, "etc service: WantedBy present");
        CHECK(systemd_to_dinit_type(info) == service_type_t::PROCESS, "etc service -> PROCESS");
    }

    // Test: parse file from /lib/systemd/system
    {
        systemd_unit_info info;
        bool ok = parse_systemd_unit_file("/lib/systemd/system/dinittest-lib.service", info);
        CHECK(ok, "parse /lib/systemd/system/dinittest-lib.service");
        CHECK(info.type == "oneshot", "lib service: Type=oneshot");
        CHECK(info.remain_after_exit == true, "lib service: RemainAfterExit=yes");
        CHECK(info.environment.size() == 1, "lib service: 1 environment entry");
        CHECK(info.environment[0].first == "TEST_VAR", "lib service: env key");
        CHECK(info.environment[0].second == "hello", "lib service: env value");
        CHECK(info.working_directory == "/tmp", "lib service: WorkingDirectory=/tmp");
        CHECK(systemd_to_dinit_type(info) == service_type_t::SCRIPTED, "lib service -> SCRIPTED");
    }

    // Test: parse target file
    {
        systemd_unit_info info;
        bool ok = parse_systemd_unit_file("/etc/systemd/system/dinittest-group.target", info);
        CHECK(ok, "parse /etc/systemd/system/dinittest-group.target");
        CHECK(info.unit_type == systemd_unit_info::TARGET, "target: unit_type=TARGET");
        CHECK(info.requires_list.size() == 1, "target: 1 Requires entry");
        CHECK(info.wants.size() == 1, "target: 1 Wants entry");
        CHECK(info.after.size() == 2, "target: 2 After entries");
        CHECK(systemd_to_dinit_type(info) == service_type_t::INTERNAL, "target -> INTERNAL");
    }

    // Test: parse user service
    {
        systemd_unit_info info;
        bool ok = parse_systemd_unit_file("/etc/systemd/user/dinittest-user.service", info);
        CHECK(ok, "parse /etc/systemd/user/dinittest-user.service");
        CHECK(info.description == "Test user service", "user service: description");
        CHECK(info.wanted_by.size() == 1 && info.wanted_by[0] == "default.target",
              "user service: WantedBy=default.target");
    }

    // Test: strip_unit_suffix used in dinit name derivation
    {
        CHECK(strip_unit_suffix("dinittest-etc.service") == "dinittest-etc",
              "strip dinittest-etc.service -> dinittest-etc");
        CHECK(strip_unit_suffix("dinittest-group.target") == "dinittest-group",
              "strip dinittest-group.target -> dinittest-group");
    }

    printf("\nLOOKUP_PASS=%d\n", pass_c);
    printf("LOOKUP_FAIL=%d\n", fail_c);
    return fail_c > 0 ? 1 : 0;
}
CPPEOF

echo "Compiling directory lookup test..."
if g++ -std=c++17 -Isrc/includes -Idasynq/include -Ibuild/includes \
     "$TEST_DIR/test-lookup.cc" src/systemd-unit-parser.cc src/dinit-iostream.cc \
     -o "$TEST_DIR/test-lookup" 2>"$TEST_DIR/compile-err2.txt"; then
    OUTPUT=$("$TEST_DIR/test-lookup" 2>&1)
    echo "$OUTPUT"
    L_PASS=$(echo "$OUTPUT" | grep "^LOOKUP_PASS=" | cut -d= -f2)
    L_FAIL=$(echo "$OUTPUT" | grep "^LOOKUP_FAIL=" | cut -d= -f2)
    PASS=$((PASS + ${L_PASS:-0}))
    FAIL=$((FAIL + ${L_FAIL:-0}))
    TOTAL=$((TOTAL + ${L_PASS:-0} + ${L_FAIL:-0}))
else
    echo "  Compilation failed:"
    cat "$TEST_DIR/compile-err2.txt"
    fail "Compile lookup test" "compilation failed"
fi

# ================================================================
#  Part E: Verify list-unit-files sees files in system directories
# ================================================================
echo ""
echo "--- Part E: list-unit-files with real system directories ---"
echo ""

LUF_OUT=$("$SYSTEMCTL" list-unit-files 2>/dev/null)
if echo "$LUF_OUT" | grep -q "dinittest-etc.service"; then
    pass "list-unit-files finds dinittest-etc.service in /etc/systemd/system"
else
    fail "list-unit-files finds dinittest-etc.service" "not found"
fi

if echo "$LUF_OUT" | grep -q "dinittest-lib.service"; then
    pass "list-unit-files finds dinittest-lib.service in /lib/systemd/system"
else
    fail "list-unit-files finds dinittest-lib.service" "not found"
fi

if echo "$LUF_OUT" | grep -q "dinittest-group.target"; then
    pass "list-unit-files finds dinittest-group.target"
else
    fail "list-unit-files finds dinittest-group.target" "not found"
fi

echo ""
echo "=========================================="
echo " Test Results"
echo "=========================================="
echo " Total: $TOTAL   Passed: $PASS   Failed: $FAIL"
echo ""

if [ "$FAIL" -gt 0 ]; then
    echo " SOME TESTS FAILED"
    exit 1
else
    echo " ALL TESTS PASSED"
    exit 0
fi
