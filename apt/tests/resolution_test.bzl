"unit tests for resolution of package dependencies"

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//apt:extensions.bzl", apt_extension = "DO_NOT_DEPEND_ON_THIS_TEST_ONLY")
load("//apt/private:deb_download.bzl", "deb_download")
load("//apt/private:deb_repository.bzl", deb_repository = "DO_NOT_DEPEND_ON_THIS_TEST_ONLY")
load("//apt/private:deb_resolver.bzl", "dependency_resolver")
load("//apt/private:lockfile.bzl", "lockfile")
load("//apt/private:version_constraint.bzl", "version_constraint")

def _parse_depends_test(ctx):
    env = unittest.begin(ctx)

    parameters = {
        " | ".join([
            "libc6 (>= 2.2.1), default-mta",
            "mail-transport-agent",
        ]): [
            {"name": "libc6", "version": (">=", "2.2.1"), "arch": None},
            [
                {"name": "default-mta", "version": None, "arch": None},
                {"name": "mail-transport-agent", "version": None, "arch": None},
            ],
        ],
        ", ".join([
            "libluajit5.1-dev [i386 amd64 powerpc mips]",
            "liblua5.1-dev [hurd-i386 ia64 s390x sparc]",
        ]): [
            {
                "name": "libluajit5.1-dev",
                "version": None,
                "arch": ["i386", "amd64", "powerpc", "mips"],
            },
            {
                "name": "liblua5.1-dev",
                "version": None,
                "arch": ["hurd-i386", "ia64", "s390x", "sparc"],
            },
        ],
        " | ".join([
            "emacs",
            "emacsen, make, debianutils (>= 1.7)",
        ]): [
            [
                {"name": "emacs", "version": None, "arch": None},
                {"name": "emacsen", "version": None, "arch": None},
            ],
            {"name": "make", "version": None, "arch": None},
            {"name": "debianutils", "version": (">=", "1.7"), "arch": None},
        ],
        ", ".join([
            "libcap-dev [!kfreebsd-i386 !hurd-i386]",
            "autoconf",
            "debhelper (>> 5.0.0)",
            "file",
            "libc6 (>= 2.7-1)",
            "libpaper1",
            "psutils",
        ]): [
            {"name": "libcap-dev", "version": None, "arch": ["!kfreebsd-i386", "!hurd-i386"]},
            {"name": "autoconf", "version": None, "arch": None},
            {"name": "debhelper", "version": (">>", "5.0.0"), "arch": None},
            {"name": "file", "version": None, "arch": None},
            {"name": "libc6", "version": (">=", "2.7-1"), "arch": None},
            {"name": "libpaper1", "version": None, "arch": None},
            {"name": "psutils", "version": None, "arch": None},
        ],
        "python3:any": [
            {"name": "python3", "version": None, "arch": ["any"]},
        ],
        "intel-oneapi-common-vars (=2025.1.0-387)": [
            {"name": "intel-oneapi-common-vars", "version": ("=", "2025.1.0-387"), "arch": None},
        ],
        " | ".join([
            "gcc-i686-linux-gnu (>= 4:10.2)",
            "gcc:i386, g++-i686-linux-gnu (>= 4:10.2)",
            "g++:i386, dpkg-cross",
        ]): [
            [
                {"name": "gcc-i686-linux-gnu", "version": (">=", "4:10.2"), "arch": None},
                {"name": "gcc", "version": None, "arch": ["i386"]},
            ],
            [
                {"name": "g++-i686-linux-gnu", "version": (">=", "4:10.2"), "arch": None},
                {"name": "g++", "version": None, "arch": ["i386"]},
            ],
            {"name": "dpkg-cross", "version": None, "arch": None},
        ],
        " | ".join([
            "gcc-x86-64-linux-gnu (>= 4:10.2)",
            "gcc:amd64, g++-x86-64-linux-gnu (>= 4:10.2)",
            "g++:amd64, dpkg-cross",
        ]): [
            [
                {"name": "gcc-x86-64-linux-gnu", "version": (">=", "4:10.2"), "arch": None},
                {"name": "gcc", "version": None, "arch": ["amd64"]},
            ],
            [
                {"name": "g++-x86-64-linux-gnu", "version": (">=", "4:10.2"), "arch": None},
                {"name": "g++", "version": None, "arch": ["amd64"]},
            ],
            {"name": "dpkg-cross", "version": None, "arch": None},
        ],
    }

    for deps, expected in parameters.items():
        actual = version_constraint.parse_depends(deps)
        asserts.equals(env, expected, actual)

    return unittest.end(env)

parse_depends_test = unittest.make(_parse_depends_test)

_test_version = "2.38.1-5"
_test_arch = "amd64"

def _make_index():
    idx = deb_repository.new()
    resolution = dependency_resolver.new([idx])

    def _add_package(idx, **kwargs):
        kwargs["architecture"] = kwargs.get("architecture", _test_arch)
        kwargs["version"] = kwargs.get("version", _test_version)
        r = "\n".join(["{}: {}".format(item[0].title(), item[1]) for item in kwargs.items()])
        idx.parse_repository(r)

    return struct(
        add_package = lambda **kwargs: _add_package(idx, **kwargs),
        resolution = resolution,
        reset = lambda: idx.reset(),
    )

def _parse_package_stanza_test(ctx):
    env = unittest.begin(ctx)
    idx = _make_index()
    idx.add_package(version = "1.0", package = "foo")

    package = idx.resolution.resolve_package(
        name = "foo",
        version = None,
        arch = _test_arch,
        requested_packages = ["foo"],
    )
    asserts.equals(env, "1.0", package["Version"])
    return unittest.end(env)

parse_package_stanza_test = unittest.make(_parse_package_stanza_test)

def _resolve_optionals_test(ctx):
    env = unittest.begin(ctx)

    idx = _make_index()

    # Should pick the first alternative
    idx.add_package(package = "libc6-dev")
    idx.add_package(package = "eject", depends = "libc6-dev | libc-dev")

    (root_package, dependencies, _) = idx.resolution.resolve_all(
        name = "eject",
        version = ("=", _test_version),
        arch = _test_arch,
        requested_packages = ["eject"],
    )
    asserts.equals(env, "eject", root_package["Package"])
    asserts.equals(env, "libc6-dev", dependencies[0]["Package"])
    asserts.equals(env, 1, len(dependencies))

    return unittest.end(env)

resolve_optionals_test = unittest.make(_resolve_optionals_test)

def _resolve_cycle_test(ctx):
    env = unittest.begin(ctx)
    idx = _make_index()
    idx.add_package(package = "root", depends = "child")
    idx.add_package(package = "child", depends = "root")

    root, dependencies, unmet = idx.resolution.resolve_all(
        name = "root",
        version = None,
        arch = _test_arch,
        requested_packages = ["root"],
    )
    asserts.equals(env, "root", root["Package"])
    asserts.equals(env, ["child"], [package["Package"] for package in dependencies])
    asserts.equals(env, [], unmet)
    return unittest.end(env)

resolve_cycle_test = unittest.make(_resolve_cycle_test)

def _lockfile_unique_dependencies_test(ctx):
    env = unittest.begin(ctx)
    index = deb_repository.new()
    index.parse_repository("""\
Package: root
Architecture: amd64
Version: 1
Depends: child
Provides: virtual-root
Filename: root.deb
SHA256: {}

Package: child
Architecture: amd64
Version: 1
Filename: child.deb
SHA256: {}
""".format("a" * 64, "b" * 64))

    lock = deb_download.resolve(
        struct(report_progress = lambda _: None),
        {"architectures": [_test_arch], "packages": ["root", "virtual-root"]},
        [index],
        True,
    )
    root = [package for package in lock.as_dict()["packages"] if package["name"] == "root"][0]
    asserts.equals(env, ["child"], [dependency["name"] for dependency in root["dependencies"]])

    # A lockfile written before the keys were left out still reads the same.
    content = lock.as_dict()
    old_packages = [
        dict(package, key = "old", dependencies = [dict(dependency, key = "old") for dependency in package["dependencies"]])
        for package in content["packages"]
    ]
    for packages in (content["packages"], old_packages):
        read = lockfile.from_json(None, json.encode(dict(content, packages = packages)))
        asserts.true(env, read.has_package("root", "1", _test_arch))
        asserts.equals(env, ["child", "root"], [package["name"] for package in read.packages()])
    return unittest.end(env)

lockfile_unique_dependencies_test = unittest.make(_lockfile_unique_dependencies_test)

def _resolve_architecture_specific_packages_test(ctx):
    env = unittest.begin(ctx)

    idx = _make_index()

    #  Should pick bar for amd64 and foo for i386
    idx.add_package(package = "foo", architecture = "i386")
    idx.add_package(package = "bar", architecture = "amd64")
    idx.add_package(package = "glibc", architecture = "all", depends = "foo [i386], bar [amd64]")

    # bar for amd64
    (root_package, dependencies, _) = idx.resolution.resolve_all(
        name = "glibc",
        version = ("=", _test_version),
        arch = "amd64",
        requested_packages = ["glibc"],
    )
    asserts.equals(env, "glibc", root_package["Package"])
    asserts.equals(env, "all", root_package["Architecture"])
    asserts.equals(env, "bar", dependencies[0]["Package"])
    asserts.equals(env, 1, len(dependencies))

    # foo for i386
    (root_package, dependencies, _) = idx.resolution.resolve_all(
        name = "glibc",
        version = ("=", _test_version),
        arch = "i386",
        requested_packages = ["glibc"],
    )
    asserts.equals(env, "glibc", root_package["Package"])
    asserts.equals(env, "all", root_package["Architecture"])
    asserts.equals(env, "foo", dependencies[0]["Package"])
    asserts.equals(env, 1, len(dependencies))

    return unittest.end(env)

resolve_architecture_specific_packages_test = unittest.make(_resolve_architecture_specific_packages_test)

def _resolve_aliases(ctx):
    env = unittest.begin(ctx)

    def with_package(**kwargs):
        def add_package(idx):
            idx.add_package(**kwargs)

        return add_package

    def check_resolves(with_packages, requested_packages = None, resolved_name = None):
        idx = _make_index()

        for package in with_packages:
            package(idx)

        requested_packages = requested_packages or ["foo"]

        (root_package, dependencies, _) = idx.resolution.resolve_all(
            name = "foo",
            version = ("=", _test_version),
            arch = "amd64",
            requested_packages = requested_packages,
        )
        asserts.equals(env, "foo", root_package["Package"])
        asserts.equals(env, "amd64", root_package["Architecture"])

        if resolved_name:
            asserts.equals(env, 1, len(dependencies))
            asserts.equals(env, resolved_name, dependencies[0]["Package"])
        else:
            asserts.equals(env, 0, len(dependencies))

    # Version match
    check_resolves([
        with_package(package = "foo", depends = "bar (>= 1.0)"),
        with_package(package = "bar", version = "0.9"),
        with_package(package = "bar-plus", provides = "bar (= 1.0)"),
    ], resolved_name = "bar-plus")

    # Version match, ignores un-versioned
    check_resolves([
        with_package(package = "foo", depends = "bar (>= 1.0)"),
        with_package(package = "bar", version = "0.9"),
        with_package(package = "bar-plus", provides = "bar (= 1.0)"),
        with_package(package = "bar-clone", provides = "bar"),
    ], resolved_name = "bar-plus")

    # Un-versioned match
    check_resolves([
        with_package(package = "foo", depends = "bar"),
        with_package(package = "bar-plus", provides = "bar"),
    ], resolved_name = "bar-plus")

    # Un-versioned match, multiple provides
    check_resolves([
        with_package(package = "foo", depends = "bar"),
        with_package(package = "bar-plus", provides = "bar, baz"),
    ], resolved_name = "bar-plus")

    # Un-versioned match, versioned provides
    check_resolves([
        with_package(package = "foo", depends = "bar"),
        with_package(package = "bar-plus", provides = "bar (= 1.0)"),
    ], resolved_name = "bar-plus")

    # Un-versioned, multiple candidates, "bar-plus" directly requested
    check_resolves([
        with_package(package = "foo", depends = "bar"),
        with_package(package = "bar-plus", provides = "bar"),
        with_package(package = "bar-plus2", provides = "bar"),
    ], requested_packages = ["foo", "bar-plus"], resolved_name = "bar-plus")

    # Un-versioned does not match with multiple candidates
    check_resolves([
        with_package(package = "foo", depends = "bar"),
        with_package(package = "bar-plus", provides = "bar"),
        with_package(package = "bar-plus2", provides = "bar"),
    ], resolved_name = None)

    return unittest.end(env)

resolve_aliases_test = unittest.make(_resolve_aliases)

def _resolve_latest_virtual_provider_test(ctx):
    env = unittest.begin(ctx)
    idx = _make_index()
    idx.add_package(package = "provider", version = "1.0", provides = "virtual (= 1.0)")
    idx.add_package(package = "provider", version = "2.0", provides = "virtual (= 2.0)")

    package = idx.resolution.resolve_package(
        name = "virtual",
        version = None,
        arch = _test_arch,
        requested_packages = ["virtual"],
    )
    asserts.equals(env, "2.0", package["Version"] if package else None)
    return unittest.end(env)

resolve_latest_virtual_provider_test = unittest.make(_resolve_latest_virtual_provider_test)

def _resolve_multiple_virtual_packages_test(ctx):
    env = unittest.begin(ctx)
    aliases = ["virtual-a", "virtual-b", "virtual-c"]

    for versions in [("1.0", "2.0"), ("2.0", "1.0")]:
        idx = _make_index()
        for version in versions:
            idx.add_package(package = "provider", version = version, provides = ", ".join(aliases))

        for alias in aliases:
            package = idx.resolution.resolve_package(
                name = alias,
                version = None,
                arch = _test_arch,
                requested_packages = [alias],
            )
            asserts.equals(env, "2.0", package["Version"] if package else None)

    return unittest.end(env)

resolve_multiple_virtual_packages_test = unittest.make(_resolve_multiple_virtual_packages_test)

def _resolution_facts_test(ctx):
    env = unittest.begin(ctx)
    reads = []

    def read(_ctx):
        reads.append(True)
        return deb_repository.new()

    def evaluate(previous, pin = "pin", transitive = True):
        facts = {}
        cfg = struct(architectures = ["amd64"], packages = [], lockfile = None, resolve_transitive = transitive)
        mctx = struct(facts = previous, report_progress = lambda _: None)
        source = struct(data = {"uri": "http://nowhere"}, fingerprint = pin, read = read)
        apt_extension.fact_lock(mctx, cfg, {"main": source}, ["main"], facts)
        return facts

    facts = evaluate({})
    asserts.equals(env, facts, evaluate(facts))
    asserts.equals(env, 1, len(reads))
    evaluate(facts, transitive = False)
    evaluate(facts, pin = "new-pin")
    asserts.equals(env, 3, len(reads))

    explicit = struct(lockfile = Label("//:explicit.lock.json"))
    asserts.equals(env, "", apt_extension.fact_lock(struct(), explicit, {}, [], {}))
    return unittest.end(env)

resolution_facts_test = unittest.make(_resolution_facts_test)

_TEST_SUITE_PREFIX = "package_resolution/"

def resolution_tests():
    """Registers the APT package resolution tests."""
    resolution_facts_test(name = _TEST_SUITE_PREFIX + "facts")
    parse_depends_test(name = _TEST_SUITE_PREFIX + "parse_depends")
    parse_package_stanza_test(name = _TEST_SUITE_PREFIX + "parse_package_stanza")
    lockfile_unique_dependencies_test(name = _TEST_SUITE_PREFIX + "lockfile_unique_dependencies")
    resolve_optionals_test(name = _TEST_SUITE_PREFIX + "resolve_optionals")
    resolve_cycle_test(name = _TEST_SUITE_PREFIX + "resolve_cycle")
    resolve_architecture_specific_packages_test(name = _TEST_SUITE_PREFIX + "resolve_architectures_specific")
    resolve_aliases_test(name = _TEST_SUITE_PREFIX + "resolve_aliases")
    resolve_latest_virtual_provider_test(name = _TEST_SUITE_PREFIX + "resolve_latest_virtual_provider")
    resolve_multiple_virtual_packages_test(name = _TEST_SUITE_PREFIX + "resolve_multiple_virtual_packages")
