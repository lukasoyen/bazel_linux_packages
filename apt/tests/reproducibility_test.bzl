"""Tests for APT repository cache eligibility."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//apt/private:deb_download.bzl", "is_download_reproducible")
load("//apt/private:deb_install.bzl", "is_install_reproducible", "testing")

def _download_reproducibility_test(ctx):
    env = unittest.begin(ctx)
    pinned = {"arch": "amd64", "sha256": "a" * 64}
    unpinned = {"arch": "amd64", "sha256": ""}
    other_arch = {"arch": "arm64", "sha256": ""}

    asserts.true(env, is_download_reproducible([pinned], "amd64"))
    asserts.false(env, is_download_reproducible([pinned, unpinned], "amd64"))
    asserts.true(env, is_download_reproducible([pinned, other_arch], "amd64"))
    asserts.false(env, is_download_reproducible([pinned, other_arch], "arm64"))
    return unittest.end(env)

download_reproducibility_test = unittest.make(_download_reproducibility_test)

def _install_reproducibility_test(ctx):
    env = unittest.begin(ctx)
    plain = {
        "fix_rpath_with_patchelf": False,
        "fix_relative_interpreter_with_patchelf": False,
        "fix_absolute_interpreter_with_patchelf": False,
        "fix_shared_interpreter_with_patchelf": False,
        "add_files": {},
        "post_install_cmd": {},
    }
    asserts.true(env, is_install_reproducible(struct(**plain)))

    patchelf = plain | {"fix_rpath_with_patchelf": True}
    asserts.true(env, is_install_reproducible(struct(**patchelf)))
    relative = patchelf | {"fix_relative_interpreter_with_patchelf": True}
    asserts.true(env, is_install_reproducible(struct(**relative)))
    shared_without_patchelf = plain | {"fix_shared_interpreter_with_patchelf": True}
    asserts.true(env, is_install_reproducible(struct(**shared_without_patchelf)))

    for name, attrs in {
        "fix_absolute_interpreter_with_patchelf": patchelf | {"fix_absolute_interpreter_with_patchelf": True},
        "fix_shared_interpreter_with_patchelf": patchelf | {"fix_shared_interpreter_with_patchelf": True},
        "add_files": plain | {"add_files": {"etc/config": Label("//:config")}},
        "post_install_cmd": plain | {"post_install_cmd": {"setup": ["sh", "-c", "pwd > location.txt"]}},
    }.items():
        asserts.false(env, is_install_reproducible(struct(**attrs)), name)
    return unittest.end(env)

install_reproducibility_test = unittest.make(_install_reproducibility_test)

def _correct_symlinks_test(ctx):
    env = unittest.begin(ctx)
    busybox = "/busybox"
    commands = []
    deleted = []

    def execute(cmd):
        commands.append(cmd)
        stdout = ""
        if cmd[1:3] == ["tar", "-tvf"]:
            stdout = "\n".join([
                "lrwxrwxrwx 0/0 0 2024-01-01 00:00 ./usr/lib/libz.so -> /lib/libz.so.1",
                "lrwxrwxrwx 0/0 0 2024-01-01 00:00 ./usr/lib/self -> .",
            ])
        return struct(return_code = 0, stdout = stdout, stderr = "")

    rctx = struct(execute = execute, delete = deleted.append)
    testing.correct_symlinks(rctx, busybox, "data.tar")

    # Links are made with the pinned busybox, not whatever `ln` the host has.
    asserts.equals(env, [busybox, "ln", "-sfn", "../../lib/libz.so.1", "./usr/lib/libz.so"], commands[1])
    asserts.equals(env, 2, len(commands))

    # Removal goes through rctx.delete so it stays inside the repository.
    asserts.equals(env, ["./usr/lib/libz.so", "./usr/lib/self"], deleted)
    return unittest.end(env)

correct_symlinks_test = unittest.make(_correct_symlinks_test)

def _install_data_file(compressed):
    commands = []
    deleted = []

    def execute(cmd):
        commands.append(cmd)
        stdout = "./usr/\n./usr/lib/libz.so.1\n" if cmd[1:3] == ["tar", "-tf"] else ""
        return struct(return_code = 0, stdout = stdout, stderr = "")

    rctx = struct(
        name = "install_test",
        execute = execute,
        delete = deleted.append,
        path = lambda value: "/repo/" + value,
    )
    path = "/download/packages/zlib/data.tar" + (".zst" if compressed else "")
    files = testing.install_data_file(rctx, "/busybox", "/zstd", path)
    return files, commands, deleted

def _install_data_file_test(ctx):
    env = unittest.begin(ctx)
    tar = "/download/packages/zlib/data.tar"
    files, commands, deleted = _install_data_file(compressed = False)
    asserts.equals(env, ["./usr/lib/libz.so.1"], files)
    asserts.equals(env, [
        ["/busybox", "tar", "-xf", tar],
        ["/busybox", "tar", "-tvf", tar],
        ["/busybox", "tar", "-tf", tar],
    ], commands)
    asserts.equals(env, [], deleted)

    # The download repository keeps the compressed archive; the install decompresses it to a temporary file.
    files, commands, deleted = _install_data_file(compressed = True)
    asserts.equals(env, ["./usr/lib/libz.so.1"], files)
    asserts.equals(env, [
        ["/zstd", "--decompress", "--force", "-o", "/repo/.data.tar", tar + ".zst"],
        ["/busybox", "tar", "-xf", "/repo/.data.tar"],
        ["/busybox", "tar", "-tvf", "/repo/.data.tar"],
        ["/busybox", "tar", "-tf", "/repo/.data.tar"],
    ], commands)
    asserts.equals(env, ["/repo/.data.tar"], deleted)
    return unittest.end(env)

install_data_file_test = unittest.make(_install_data_file_test)
