"""Run after rebuilding all shipped DataMall layers from the same cache."""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import shp

layers = ["CyclingPath", "Footpath", "CoveredLinkWay", "TrafficLight",
          "PedestrainOverheadbridge_UnderPass", "SchoolZone", "SilverZone", "TrainStationExit"]
oldest = min(shp.fetched(layer) for layer in layers)
out = Path(__file__).resolve().parents[2] / "cyclingskibidi/datamall-date.txt"
out.write_text(oldest + "\n")
print("Oldest shipped DataMall map layer:", oldest)
