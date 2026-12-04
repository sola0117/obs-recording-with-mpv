local ffi = require("ffi")
local mpv_control = require("mpv_control")

if mpv_control.platform() ~= "macos" then
    print("skipped (macOS only)")
    return
end

local function assert_equal(actual, expected, message)
    if actual ~= expected then
        error(string.format(
            "%s\nexpected: %s\nactual:   %s",
            message or "values differ",
            tostring(expected),
            tostring(actual)
        ))
    end
end

assert(mpv_control.is_supported(), "macOS backend must be supported")
assert_equal(mpv_control.default_ipc_endpoint(), "/tmp/mpvsocket")
assert_equal(mpv_control.normalize_ipc_endpoint("/tmp/custom.sock"), "/tmp/custom.sock")
assert_equal(
    mpv_control.normalize_executable_path("/Applications/mpv.app"),
    "/Applications/mpv.app/Contents/MacOS/mpv"
)
assert(not mpv_control.paths_equal("/tmp/Video.mp4", "/tmp/video.mp4"))

-- UTF-8パスと上書き禁止リネームを実ファイルで確認する。
local base_seed = os.tmpname()
os.remove(base_seed)
local base = base_seed .. " 日本語 (macOS)"
local source = base .. ".source"
local destination = base .. ".destination"
local collision_source = base .. ".collision-source"
local collision_destination = base .. ".collision-destination"

local function write_file(path, content)
    local file = assert(io.open(path, "wb"))
    assert(file:write(content))
    assert(file:close())
end

write_file(source, "recording")
assert(mpv_control.file_exists(source), "source file was not detected")
assert(mpv_control.move_file(source, destination))
assert(not mpv_control.file_exists(source), "source remained after rename")
assert(mpv_control.file_exists(destination), "renamed file was not detected")

write_file(collision_source, "source")
write_file(collision_destination, "destination")
local moved = mpv_control.move_file(collision_source, collision_destination)
assert(not moved, "existing destination must not be overwritten")
assert(mpv_control.file_exists(collision_source), "collision source was lost")

-- 実際のAF_UNIXソケットを使い、双方向IPCを確認する。
ffi.cdef([[
struct ORWM_test_sockaddr_un {
    unsigned char sun_len;
    unsigned char sun_family;
    char sun_path[104];
};
int bind(int socket, const void *address, unsigned int address_len);
int listen(int socket, int backlog);
int accept(int socket, void *address, unsigned int *address_len);
int unlink(const char *path);
int usleep(unsigned int microseconds);
]])

local C = ffi.C
local AF_UNIX = 1
local SOCK_STREAM = 1
local socket_seed = os.tmpname()
os.remove(socket_seed)
local socket_path = socket_seed .. ".sock"
C.unlink(socket_path)

local server_fd = C.socket(AF_UNIX, SOCK_STREAM, 0)
assert(server_fd >= 0, "server socket creation failed")

local address = ffi.new("struct ORWM_test_sockaddr_un")
address.sun_len = 2 + #socket_path
address.sun_family = AF_UNIX
ffi.copy(address.sun_path, socket_path, #socket_path)
local bind_result = C.bind(server_fd, address, address.sun_len)
assert_equal(
    bind_result,
    0,
    string.format("server bind failed (errno=%d, path=%s)", ffi.errno(), socket_path)
)
assert_equal(C.listen(server_fd, 1), 0, "server listen failed")

local client, connect_error = mpv_control.connect(socket_path)
assert(client, "client connect failed: " .. tostring(connect_error))
local accepted_fd = C.accept(server_fd, nil, nil)
assert(accepted_fd >= 0, "server accept failed")

local flags = C.fcntl(client.fd, 3) -- F_GETFL
assert(flags >= 0 and require("bit").band(flags, 4) ~= 0, "client socket must be nonblocking")
assert_equal(client:read_available(), "", "an idle socket must return immediately")

assert(client:write_line('{"command":["get_property","pause"]}'))
local receive_buffer = ffi.new("char[4096]")
local received = C.recv(accepted_fd, receive_buffer, 4096, 0)
assert(received > 0, "server did not receive IPC command")
assert_equal(
    ffi.string(receive_buffer, received),
    '{"command":["get_property","pause"]}\n',
    "IPC command differs"
)

local reply = '{"data":true,"error":"success"}\n'
assert(C.send(accepted_fd, reply, #reply, 0) == #reply, "server reply failed")
assert_equal(client:read_available(), reply, "IPC reply differs")

client:close()
C.close(accepted_fd)
C.close(server_fd)
C.unlink(socket_path)

-- posix_spawnと子プロセス回収を確認する。
local launched, pid = mpv_control.launch("/usr/bin/true", {})
assert(launched and pid > 0, "posix_spawn failed: " .. tostring(pid))
local running = true
for _ = 1, 100 do
    running = mpv_control.reap_processes()
    if not running then break end
    C.usleep(10000)
end
assert(not running, "spawned child was not reaped")

os.remove(destination)
os.remove(collision_source)
os.remove(collision_destination)

print("ok")
