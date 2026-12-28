"""python3 rehearse.py [first|second]: runs the rehearsal, both legs without an argument. scripts/upgrade_rehearsal.sh is the command."""
import os
import shutil
import signal
import sys

import first
import flow
from lib import NO_LANE, Clock, Cluster, archive, nine, sh

LEGS = {"first": first.Leg, "second": flow.Leg}


def main(names, work):
    if [n for n in names if n not in LEGS]:
        sys.exit("usage: upgrade_rehearsal.sh [first|second]")
    # a stopped run stops its releases and its Postgres too
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    clock, cluster = Clock(), Cluster(work + "/pg")
    try:
        for name in names or LEGS:
            tree = "%s/new-%s" % (work, name)
            archive(nine(), tree)
            sh("mix deps.get", cwd=tree + "/samen_core", env=NO_LANE)
            leg = LEGS[name](work, cluster, tree, clock)
            try:
                leg.run()
            finally:
                leg.stop()
            shutil.rmtree(tree, ignore_errors=True)
        clock.report()
    finally:
        cluster.stop()


if __name__ == "__main__":
    main(sys.argv[1:], os.environ["SAMEN_REHEARSAL_WORK"])
