"""Server import prototype for Navidrome Hyperstream."""

import sys

from . import external_hook

# Existing installations can still load the original configured callback.
mornye_hook = external_hook
sys.modules[__name__ + ".mornye_hook"] = external_hook
