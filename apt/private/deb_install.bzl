"repository rule for extracting debian archives into a install dir"

load("//apt/private:util.bzl", "util")

def _correct_symlinks(rctx, busybox, path):
    cmd = [busybox, "tar", "-tvf", str(path)]
    result = rctx.execute(cmd)
    if result.return_code:
        fail("Failed to list data file: {} ({}, {}, {})".format(
            " ".join(cmd),
            result.return_code,
            result.stdout,
            result.stderr,
        ))
    for line in result.stdout.splitlines():
        if line.startswith("l"):  # symbolic link
            (name, _, target) = line.split(" ")[-3:]
            if target.startswith("/"):  # symlinking into the host filesystem
                rctx.delete(name)

                # we get something like './some/path/lib.so` from `tar -tv`
                # so we subtract 2 for the leading `.` and the filename
                levels = [".." for _ in range(len(name.split("/")) - 2)]
                new_target = "/".join(levels) + target

                # preferably this would be a`rctx.symlink(new_target, name)`
                # but that normalizes `new_target`
                link = [busybox, "ln", "-sfn", new_target, name]
                result = rctx.execute(link)
                if result.return_code:
                    fail("Failed to relink {}: {} ({}, {})".format(name, " ".join(link), result.return_code, result.stderr))
            if target == "." and name != "./":
                rctx.delete(name)

def _extract_data_file(rctx, busybox, path):
    cmd = [busybox, "tar", "-xf", str(path)]
    result = rctx.execute(cmd)
    if result.return_code:
        fail("Failed to extract data file: {} ({}, {}, {})".format(
            " ".join(cmd),
            result.return_code,
            result.stdout,
            result.stderr,
        ))
    _correct_symlinks(rctx, busybox, path)

def _list_for_manifest(rctx, busybox, path):
    cmd = [busybox, "tar", "-tf", str(path)]
    result = rctx.execute(cmd)
    if result.return_code:
        fail("Failed to list data file: {} ({}, {}, {})".format(
            " ".join(cmd),
            result.return_code,
            result.stdout,
            result.stderr,
        ))

    paths = []
    for line in result.stdout.splitlines():
        if not line.endswith("/"):
            paths.append(line)
    return paths

def _decompress_data_file(rctx, zstd, path):
    if path.endswith(".bz2"):
        fail("{}: unsupported bzip2 compression for {}".format(rctx.name, path))

    output = str(rctx.path(".data.tar"))
    cmd = [zstd, "--decompress", "--force", "-o", output, path]
    result = rctx.execute(cmd)
    if result.return_code:
        fail("Failed to decompress data file: {} ({}, {}, {})".format(
            " ".join(cmd),
            result.return_code,
            result.stdout,
            result.stderr,
        ))
    return output

def _install_data_file(rctx, busybox, zstd, path):
    """Extracts a package data archive into the repository and returns the files it holds."""
    tar = path if path.endswith(".tar") else _decompress_data_file(rctx, zstd, path)
    _extract_data_file(rctx, busybox, tar)
    files = _list_for_manifest(rctx, busybox, tar)
    if tar != path:
        rctx.delete(tar)
    return files

# Exposed for tests only.
testing = struct(
    correct_symlinks = _correct_symlinks,
    install_data_file = _install_data_file,
)

def _list_files(rctx, busybox, directory = ".", *args):
    if not rctx.path(directory).exists:
        return []
    cmd = [busybox, "find", "-L", directory, "-type", "f"] + list(args)
    result = rctx.execute(cmd)
    if result.return_code:
        fail("Failed to list files {} ({}, {}, {})".format(
            " ".join(cmd),
            result.return_code,
            result.stdout,
            result.stderr,
        ))
    return result.stdout.splitlines()

def _read_ld_so_conf(rctx, path):
    result = []
    for line in rctx.read(path).splitlines():
        if not line.startswith("#"):
            result.append(line.strip())
    return result

def _fixup_rpath(rctx, patchelf, path, lib_paths):
    # The levels we need to travers up from $ORIGIN.
    levels = "/".join([".." for _ in range(len(path.split("/")) - 1)])
    rpath = ":".join(["$ORIGIN/{}{}".format(levels, lib) for lib in lib_paths])

    cmd = [patchelf, "--add-rpath", rpath, path]
    result = rctx.execute(cmd)
    if result.return_code:
        if "patchelf: not an ELF executable" in result.stderr:
            return
        if "patchelf: wrong ELF type" in result.stderr:
            return
        if "patchelf: missing ELF header" in result.stderr:
            return
        fail("Failed to add RPATH: {} ({}, {}, {})".format(
            " ".join(cmd),
            result.return_code,
            result.stdout,
            result.stderr,
        ))

def _fixup_interpreter(rctx, patchelf, path, interpreter):
    cmd = [patchelf, "--set-interpreter", interpreter, path]
    result = rctx.execute(cmd)
    if result.return_code:
        if "patchelf: not an ELF executable" in result.stderr:
            return
        if "patchelf: cannot find section '.interp'" in result.stderr:
            return
        if "patchelf: wrong ELF type" in result.stderr:
            return
        if "patchelf: missing ELF header" in result.stderr:
            return
        fail("Failed to set interpreter: {} ({}, {}, {})".format(
            " ".join(cmd),
            result.return_code,
            result.stdout,
            result.stderr,
        ))

def _find_interpreter(rctx, busybox, arch, multiarch, loader):
    # Look up the ABI entry point, which may be a symlink to a versioned loader.
    # Packages for merged-/usr systems can contain only the usr/lib paths.
    if loader:
        for directory in ("lib/" + multiarch, "usr/lib/" + multiarch, "lib64", "lib", "usr/lib64", "usr/lib"):
            path = rctx.path(directory + "/" + loader)
            if path.exists:
                return str(path.realpath)

    candidates = _list_files(
        rctx,
        busybox,
        "lib64/",
        "-name",
        "ld-linux-{}.so*".format(arch.replace("_", "-")),
    )
    for path in sorted(candidates, reverse = True):
        return str(rctx.path(path).realpath)
    return None

def _run(rctx, busybox, *args, cleanup = None):
    cmd = [busybox] + list(args)
    result = rctx.execute(cmd)
    if result.return_code:
        if cleanup != None:
            rctx.execute([busybox, "rm", "-f", cleanup])
        fail("Failed to run: {} ({}, {}, {})".format(
            " ".join(cmd),
            result.return_code,
            result.stdout,
            result.stderr,
        ))
    return result.stdout

def _share_interpreter(rctx, busybox, interpreter):
    # Repositories live in <output_user_root>/<output_base>/external/<name>.
    root = rctx.path(".").realpath.dirname.dirname.dirname
    digest = _run(rctx, busybox, "sha256sum", interpreter).split(" ")[0]
    shared_dir = "{}/bazel_linux_packages/{}".format(root, digest)
    shared_interpreter = "{}/{}".format(shared_dir, rctx.path(interpreter).basename)

    if rctx.execute([busybox, "cmp", "-s", interpreter, shared_interpreter]).return_code:
        # Stage each copy next to its destination so the rename stays on one filesystem.
        _run(rctx, busybox, "mkdir", "-p", shared_dir)
        temporary = _run(rctx, busybox, "mktemp", shared_interpreter + ".XXXXXX").removesuffix("\n")
        _run(rctx, busybox, "cp", interpreter, temporary, cleanup = temporary)
        _run(rctx, busybox, "chmod", "700", temporary, cleanup = temporary)
        _run(rctx, busybox, "mv", "-fT", temporary, shared_interpreter, cleanup = temporary)

    rctx.watch(shared_interpreter)
    return shared_interpreter

def _fixup_executables(rctx, busybox, patchelf, arch, multiarch, loader):
    rctx.report_progress("Fixing executable and libraries")
    pwd = str(rctx.path(".").realpath) + "/"

    lib_paths = []
    for path in sorted(_list_files(rctx, busybox, "etc/ld.so.conf.d/")):
        lib_paths.extend(_read_ld_so_conf(rctx, path))

    seen = dict()

    interpreter_path = None
    interpreter = _find_interpreter(rctx, busybox, arch, multiarch, loader)
    if interpreter != None:
        # We don't want to rpath patch the ld*.so
        seen[interpreter.removeprefix(pwd)] = True

        if rctx.attr.fix_relative_interpreter_with_patchelf:
            # This is the interpreter path as it appears under Bazel's external repo layout.
            # buildifier: disable=external-path
            interpreter_path = "./external/{}/{}".format(rctx.attr.name, interpreter.removeprefix(pwd))
        if rctx.attr.fix_absolute_interpreter_with_patchelf:
            interpreter_path = interpreter
        if rctx.attr.fix_shared_interpreter_with_patchelf:
            interpreter_path = _share_interpreter(rctx, busybox, interpreter)

    for directory in rctx.attr.patchelf_dirs:
        directory = directory.format(arch = arch, multiarch = multiarch)
        for path in _list_files(rctx, busybox, directory, "-maxdepth", "1"):
            realpath = str(rctx.path(path).realpath).removeprefix(pwd)
            if realpath not in seen and not any([realpath.endswith(e) for e in (".o", ".a")]):
                _fixup_rpath(rctx, patchelf, realpath, lib_paths)
                if interpreter_path != None:
                    _fixup_interpreter(rctx, patchelf, realpath, interpreter_path)
                seen[realpath] = True

    return interpreter_path

# Debian architecture -> (uname -m, Debian multiarch tuple, glibc loader soname).
# The suffix is part of the ELF interpreter name recorded in PT_INTERP.
# See the ld.so column in https://wiki.debian.org/ArchitectureSpecificsMemo.
_ARCHITECTURES = {
    "amd64": ("x86_64", "x86_64-linux-gnu", "ld-linux-x86-64.so.2"),
    "arm64": ("aarch64", "aarch64-linux-gnu", "ld-linux-aarch64.so.1"),
    "ppc64el": ("ppc64le", "powerpc64le-linux-gnu", "ld64.so.2"),
}

def is_install_reproducible(attrs):
    """Whether the install uses only operations that produce a reproducible sysroot."""

    # Absolute and shared interpreters embed paths specific to the local Bazel installation.
    absolute_interpreter = attrs.fix_rpath_with_patchelf and (
        attrs.fix_absolute_interpreter_with_patchelf or attrs.fix_shared_interpreter_with_patchelf
    )
    return not (absolute_interpreter or attrs.add_files or attrs.post_install_cmd)

def _deb_install_impl(rctx):
    busybox = util.get_host_tool(rctx, "busybox", "bin/busybox")
    patchelf = util.get_host_tool(rctx, "patchelf", "bin/patchelf")
    zstd = util.get_host_tool(rctx, "zstd", "zstd")
    index = json.decode(rctx.read(util.get_repo_path(rctx, rctx.attr.source, "index.json")))
    interpreter_path = None

    # otherwise assume we are in the initial lockfile generation
    if index:
        if rctx.attr.architecture not in index:
            fail(
                "Misconfigured `install()`. Can not find the provided architecture {} in packages from {}".format(rctx.attr.architecture, rctx.attr.source),
            )

        architecture = rctx.attr.architecture
        arch, multiarch, loader = _ARCHITECTURES.get(architecture, (architecture, architecture + "-linux-gnu", None))

        manifest = dict()
        for package in index[rctx.attr.architecture]:
            label = Label(package)
            path = rctx.path(label)
            rctx.watch(path)
            rctx.report_progress("Extracting data from package {}/{}".format(path.dirname.basename, path.basename))
            data_tar = label.name.rpartition("/")[0] + "/data.tar"
            manifest[data_tar] = _install_data_file(rctx, busybox, zstd, str(path))

        if rctx.attr.fix_rpath_with_patchelf:
            interpreter_path = _fixup_executables(rctx, busybox, patchelf, arch, multiarch, loader)

        for (path, label) in rctx.attr.add_files.items():
            rctx.symlink(label, path.format(arch = arch))

        for name, cmd in rctx.attr.post_install_cmd.items():
            result = rctx.execute(cmd)
            if result.return_code:
                fail("Failed run command {}: {} ({}, {}, {})".format(
                    name,
                    " ".join(cmd),
                    result.return_code,
                    result.stdout,
                    result.stderr,
                ))

        rctx.file(
            "install_manifest.json",
            json.encode_indent(manifest),
            executable = False,
        )

    defs = 'def with_repository_prefix(path): return "external/{}/{{}}".format(path)\n'.format(rctx.attr.name)
    if rctx.attr.fix_shared_interpreter_with_patchelf:
        defs += "INTERPRETER = {}\n".format(repr(interpreter_path or ""))
    rctx.file("defs.bzl", defs, executable = False)

    rctx.template(
        "BUILD.bazel",
        rctx.attr.build_file,
        {
            "{target_name}": rctx.attr.source,
            "{glob_pattern}": ", ".join([repr(p) for p in rctx.attr.glob_pattern]),
            "{glob_excludes}": ", ".join([repr(p) for p in rctx.attr.glob_excludes]),
        } | rctx.attr.build_file_substitutions,
        executable = False,
    )

    if hasattr(rctx, "repo_metadata"):
        return rctx.repo_metadata(reproducible = is_install_reproducible(rctx.attr))
    return None

deb_install = repository_rule(
    implementation = _deb_install_impl,
    attrs = {
        "apparent_name": attr.string(mandatory = True),
        "architecture": attr.string(mandatory = True),
        "source": attr.string(mandatory = True),
        "fix_rpath_with_patchelf": attr.bool(mandatory = True),
        "fix_relative_interpreter_with_patchelf": attr.bool(mandatory = True),
        "fix_absolute_interpreter_with_patchelf": attr.bool(mandatory = True),
        "fix_shared_interpreter_with_patchelf": attr.bool(mandatory = True),
        "patchelf_dirs": attr.string_list(mandatory = True),
        "add_files": attr.string_keyed_label_dict(mandatory = True),
        "post_install_cmd": attr.string_list_dict(mandatory = True),
        "build_file": attr.label(mandatory = True),
        "build_file_substitutions": attr.string_dict(mandatory = True),
        "glob_pattern": attr.string_list(mandatory = True),
        "glob_excludes": attr.string_list(mandatory = True),
    },
)
