# Test cases for rules.yml: `semgrep --test lint/semgrep/`.
# A `ruleid:` comment says the next line must be reported, `ok:` that it must not.

import math

import numpy as np
import polars as pl


def finite(x, xs):
    # ruleid: isnan-without-isinf
    if math.isnan(x):
        return None
    # ruleid: isnan-without-isinf
    if np.isnan(xs).any():
        return None
    # ok: isnan-without-isinf
    if math.isnan(x) or math.isinf(x):
        return None
    # ok: isnan-without-isinf
    if math.isinf(x) or math.isnan(x):
        return None
    # ok: isnan-without-isinf
    return math.isfinite(x)


def fills(df: pl.DataFrame):
    # ruleid: fill-null-constant
    df = df.with_columns(pl.col("a").fill_null(0))
    # ruleid: fill-null-constant
    df = df.with_columns(pl.col("b").fill_null(1.0))
    # ruleid: fill-null-constant
    df = df.with_columns(pl.col("c").fill_null(False))
    # ruleid: fill-null-constant
    df = df.with_columns(pl.col("d").fill_null("none"))
    # ruleid: fill-null-constant
    df = df.with_columns(pl.col("e").fill_null(value=0))
    # ok: fill-null-constant
    df = df.with_columns(pl.col("f").fill_null(strategy="forward"))
    # ok: fill-null-constant
    df = df.with_columns(pl.col("g").fill_null(pl.col("h")))
    # ok: fill-null-constant
    df = df.with_columns(
        pl.col("i").fill_null(0)
    )  # nosemgrep: fill-null-constant - a missing count is no trades
    return df


def tallies(counts: dict, key):
    # ruleid: dict-get-zero-default
    a = counts.get(key, 0)
    # ruleid: dict-get-zero-default
    b = counts.get(key, 0.0)
    # ok: dict-get-zero-default
    c = counts.get(key)
    # ok: dict-get-zero-default
    d = counts.get(key, None)
    return a, b, c, d
