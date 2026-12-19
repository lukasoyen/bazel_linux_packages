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
        "post_install_cmd_reproducible": False,
    }
    asserts.true(env, is_install_reproducible(struct(**plain)))

    patchelf = plain | {"fix_rpath_with_patchelf": True}
    asserts.true(env, is_install_reproducible(struct(**patchelf)))
    relative = patchelf | {"fix_relative_interpreter_with_patchelf": True}
    asserts.true(env, is_install_reproducible(struct(**relative)))
    shared_without_patchelf = plain | {"fix_shared_interpreter_with_patchelf": True}
    asserts.true(env, is_install_reproducible(struct(**shared_without_patchelf)))
    declared_cmd = plain | {
        "post_install_cmd": {"listing": ["sh", "-c", "find . -type l | LC_ALL=C sort > links.txt"]},
        "post_install_cmd_reproducible": True,
    }
    asserts.true(env, is_install_reproducible(struct(**declared_cmd)))

    for name, attrs in {
        "fix_absolute_interpreter_with_patchelf": patchelf | {"fix_absolute_interpreter_with_patchelf": True},
        "fix_shared_interpreter_with_patchelf": patchelf | {"fix_shared_interpreter_with_patchelf": True},
        "add_files": plain | {"add_files": {"etc/config": Label("//:config")}},
        "post_install_cmd": plain | {"post_install_cmd": {"setup": ["sh", "-c", "pwd > location.txt"]}},
        "post_install_cmd_reproducible with add_files": plain | {
            "add_files": {"etc/config": Label("//:config")},
            "post_install_cmd": {"setup": ["true"]},
            "post_install_cmd_reproducible": True,
        },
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
