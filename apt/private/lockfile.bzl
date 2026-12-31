"lock"

load("@bazel_skylib//lib:new_sets.bzl", "sets")
load(":util.bzl", "util")

def _make_package_key(name, version, arch):
    return "%s_%s_%s" % (
        util.sanitize(name),
        util.sanitize(version),
        arch,
    )

def _package_key(package, arch):
    return _make_package_key(package["Package"], package["Version"], arch)

def _add_package(lock, package, arch):
    k = _package_key(package, arch)
    if k in lock.fast_package_lookup:
        return
    lock.packages.append({
        "name": package["Package"],
        "version": package["Version"],
        "url": "%s/%s" % (package["Root"], package["Filename"]),
        "sha256": package["SHA256"],
        "arch": arch,
        "dependencies": [],
    })
    lock.fast_package_lookup[k] = len(lock.packages) - 1
    lock.fast_package_dependencies_lookup[k] = sets.make()

def _add_package_dependency(lock, package, dependency, arch):
    k = _package_key(package, arch)
    if k not in lock.fast_package_lookup:
        fail("Broken state: %s is not in the lockfile." % package["Package"])
    i = lock.fast_package_lookup[k]

    dependency_key = _package_key(dependency, arch)
    if not sets.contains(lock.fast_package_dependencies_lookup[k], dependency_key):
        lock.packages[i]["dependencies"].append(dict(
            name = dependency["Package"],
            version = dependency["Version"],
        ))
        lock.fast_package_dependencies_lookup[k] = sets.insert(lock.fast_package_dependencies_lookup[k], dependency_key)

def _has_package(lock, name, version, arch):
    key = "%s_%s_%s" % (util.sanitize(name), util.sanitize(version), arch)
    return key in lock.fast_package_lookup

def _sort_sources(sources):
    new_sources = {}
    for key in sources:
        if type(sources[key]) == type([]):
            new_sources[key] = sorted(sources[key])
        else:
            new_sources[key] = sources[key]
    return new_sources

def _sort_input_data(input_data):
    new_input_data = {}
    for key in input_data:
        if key == "sources":
            new_sources = []
            for source in input_data[key]:
                new_sources.append(_sort_sources(source))
            new_sources = sorted(new_sources, key = lambda x: x["uri"])
            new_input_data[key] = new_sources
        elif type(input_data[key]) == type([]):
            new_input_data[key] = sorted(input_data[key])
        else:
            new_input_data[key] = input_data[key]
    return new_input_data

def _locked_package_key(package):
    return _make_package_key(package["name"], package["version"], package["arch"])

def _dependency_keys(package):
    return [
        _make_package_key(dependency["name"], dependency["version"], package["arch"])
        for dependency in package["dependencies"]
    ]

def _sort_packages(packages):
    for p in packages:
        p["dependencies"] = [
            dependency
            for _, dependency in sorted(zip(_dependency_keys(p), p["dependencies"]), key = lambda x: x[0])
        ]
    return sorted(packages, key = _locked_package_key)

def _create(rctx, lock):
    def as_dict():
        return dict(version = lock.version, input_data = lock.input_data, packages = _sort_packages(lock.packages))

    return struct(
        has_package = lambda *args, **kwargs: _has_package(lock, *args, **kwargs),
        add_package = lambda *args, **kwargs: _add_package(lock, *args, **kwargs),
        add_package_dependency = lambda *args, **kwargs: _add_package_dependency(lock, *args, **kwargs),
        packages = lambda: lock.packages,
        input_data_equals = lambda new_input_data: lock.input_data == _sort_input_data(new_input_data),
        as_dict = as_dict,
        write = lambda out: rctx.file(out, json.encode_indent(as_dict()), executable = False),
    )

def _empty(rctx, input_data):
    lock = struct(
        version = 2,
        input_data = _sort_input_data(input_data),
        packages = list(),
        fast_package_lookup = dict(),
        fast_package_dependencies_lookup = dict(),
    )
    return _create(rctx, lock)

def _from_json(rctx, content):
    lock = json.decode(content)
    if lock["version"] != 2:
        fail("Invalid lockfile version. Delete the lockfile and recreate.")

    lock = struct(
        version = lock["version"],
        input_data = _sort_input_data(lock.get("input_data", {})),
        packages = _sort_packages(lock["packages"]),
        fast_package_lookup = dict(),
        fast_package_dependencies_lookup = dict(),
    )
    for (i, package) in enumerate(lock.packages):
        lock.packages[i] = package
        package_key = _locked_package_key(package)
        lock.fast_package_lookup[package_key] = i
        lock.fast_package_dependencies_lookup[package_key] = sets.make(_dependency_keys(package))
    return _create(rctx, lock)

lockfile = struct(
    empty = _empty,
    from_json = _from_json,
    make_package_key = _make_package_key,
)
