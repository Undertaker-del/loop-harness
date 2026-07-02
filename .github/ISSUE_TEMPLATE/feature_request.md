---
name: Feature request
about: Propose an improvement
labels: enhancement
---

**Problem / failure mode this addresses**
The harness is organized around closing unattended-loop failure modes (no objective gate, silent stops, over-broad permissions, unbounded cost, spinning). Which one does this target — or what new failure mode have you hit?

**Proposed change**

**Safety considerations**
Does this widen any permission profile, add a network path inside the loop, or weaken an exit gate? (Changes that loosen `settings/*.json` deny lists need a strong justification.)
