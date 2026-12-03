"""Backbone generation: methods that produce a chain rather than folding one.

The sibling of `pymol.predictors`, and separate from it for the reason
`generators.base` gives at length: a predictor's input is chain sequences, a
generator's is a target structure. See docs/generators.md.
"""
import os

from . import registry

#: Set (to anything) to offer the rfd4 generator. RFD4-Proteina (#932) is not yet
#: released: without this, `binder_design rfd4` reports an unknown generator and rfd4
#: is left out of Tab completion and `registry.available()`.
RFD4_ENV = 'RAYMOL_EXPERIMENTAL_RFD4'


def rfd4_enabled():
    return bool(os.environ.get(RFD4_ENV))


def register_rfd4():
    """Make rfd4 reachable regardless of RAYMOL_EXPERIMENTAL_RFD4 (tests, dev sessions)."""
    from .rfd4 import RFD4Generator
    registry.register(RFD4Generator(), replace=True)


def _register_builtins():
    """Register the generators that ship with RayMol. Idempotent."""
    from .rfd3 import RFD3Generator
    registry.register(RFD3Generator(), replace=True)
    if rfd4_enabled():
        register_rfd4()


_register_builtins()
