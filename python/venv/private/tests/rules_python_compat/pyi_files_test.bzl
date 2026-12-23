"""Unittests verifying `pyi_srcs` and `pyi_deps` are reported by `PyInfo`."""

load("@bazel_skylib//lib:unittest.bzl", "analysistest", "asserts")
load("//python:py_info.bzl", "PyInfo")

def _pyi_files_test_impl(ctx):
    env = analysistest.begin(ctx)
    info = analysistest.target_under_test(env)[PyInfo]

    asserts.equals(
        env,
        sorted(ctx.attr.direct),
        sorted([file.basename for file in info.direct_pyi_files.to_list()]),
    )
    asserts.equals(
        env,
        sorted(ctx.attr.transitive),
        sorted([file.basename for file in info.transitive_pyi_files.to_list()]),
    )

    return analysistest.end(env)

pyi_files_test = analysistest.make(
    _pyi_files_test_impl,
    attrs = {
        "direct": attr.string_list(
            doc = "Basenames expected in `PyInfo.direct_pyi_files`.",
        ),
        "transitive": attr.string_list(
            doc = "Basenames expected in `PyInfo.transitive_pyi_files`.",
        ),
    },
)
