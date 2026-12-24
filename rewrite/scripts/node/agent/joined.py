"""This machine as a node of a real ngd: `node.py` with the control plane of `../fakes.py`."""
import shutil

from fakes import Wrong
from node import W, Node, read


class Joined(Node):
    def __init__(self, ngd, *how, **more):
        self.ngd = ngd
        super().__init__(*how, **more)

    def open(self):
        shutil.copy(self.ngd.join("one"), W + "/join")

    def joined(self):
        return "ng-agent: session" in read(W + "/agent.log")

    def until(self, *what):
        try:
            return super().until(*what)
        except SystemExit as e:
            raise Wrong(e)
