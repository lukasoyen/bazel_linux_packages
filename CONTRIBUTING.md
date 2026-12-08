# How to Contribute

## Using devcontainers

If you are using [devcontainers](https://code.visualstudio.com/docs/devcontainers/containers)
and/or [codespaces](https://github.com/features/codespaces) then you can start
contributing immediately and skip the next step.

## Formatting

Starlark files should be formatted by buildifier.
We suggest using a pre-commit hook to automate this.
First [install pre-commit](https://pre-commit.com/#installation),
then run

```shell
pre-commit install
```

Otherwise later tooling on CI will yell at you about formatting/linting violations.

## Updating BUILD files

Some targets are generated from sources.
Currently this is just the `bzl_library` targets.
Run `bazel run //:gazelle` to keep them up-to-date.

## Using this as a development dependency of other rules

You'll commonly find that you develop in another workspace, such as
some other ruleset that depends on `bazel_linux_packages`, or in a nested
workspace in the integration_tests folder.

To always tell Bazel to use this directory rather than some release
artifact or a version fetched from the internet, run this from this
directory:

```sh
OVERRIDE="--override_module=bazel_linux_packages=$(pwd)/bazel_linux_packages"
echo "common $OVERRIDE" >> ~/.bazelrc
```

This means that any usage of `@bazel_linux_packages` on your system will point to this folder.

## Releasing

Run the [Tag a Release workflow](https://github.com/lukasoyen/bazel_linux_packages/actions/workflows/tag.yaml)
to calculate the next version from conventional commits and run CI for the new tag.
If the tag was created but CI did not start, dispatch CI for that tag with `gh workflow run ci.yaml --ref TAG`, replacing `TAG` with the release tag.

If you need control over the next release version, for example when making a release candidate for a new major,
then: tag the repo and push the tag, for example

```sh
% git fetch
% git tag v1.0.0-rc0 origin/main
% git push origin v1.0.0-rc0
```

After CI creates the GitHub release, the Publish to BCR job pushes the registry entry to the fork.
Use the link in that job's log to open the Bazel Central Registry pull request.
