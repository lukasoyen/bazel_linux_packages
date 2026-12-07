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
    plain = {"fix_rpath_with_patchelf": False, "add_files": {}, "post_install_cmd": {}}
    asserts.true(env, is_install_reproducible(struct(**plain)))

    for option, value in {
        "fix_rpath_with_patchelf": True,
        "add_files": {"etc/config": Label("//:config")},
        "post_install_cmd": {"setup": ["sh", "-c", "pwd > location.txt"]},
    }.items():
        attrs = struct(**(plain | {option: value}))
        asserts.false(env, is_install_reproducible(attrs), option)
    return unittest.end(env)

install_reproducibility_test = unittest.make(_install_reproducibility_test)
