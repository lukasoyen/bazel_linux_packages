"""Tests for APT repository cache eligibility."""

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//apt/private:deb_download.bzl", "is_download_reproducible")
load("//apt/private:deb_install.bzl", "is_install_reproducible")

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
