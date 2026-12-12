------------------------- MODULE ModelE1NaiveApprove -------------------------
(* Approve of a parked job as first built: it refuses a state file that   *)
(* says it needs a human, but a missing file counts as "not stopped by    *)
(* the autopilot" and passes. A sign 3 raised before job-state init       *)
(* leaves no file. Try again itself is guarded. Expected to FAIL.         *)
EXTENDS Naturals

VARIABLES status, stopRec

vars == <<status, stopRec>>

Sign3 == stopRec \in {"kind3", "legacy3", "missing3"}

TypeOK == /\ status \in {"ready", "parked", "dropped"}
          /\ stopRec \in {"none", "kind2", "kind3", "legacy2", "legacy3", "missing2", "missing3"}

Init == status = "ready" /\ stopRec = "none"

Park == /\ status = "ready" /\ status' = "parked" /\ stopRec' \in {"kind2", "legacy2", "missing2"}

StopSign3 == /\ status = "ready" /\ status' = "parked" /\ stopRec' \in {"kind3", "legacy3", "missing3"}

Reset == /\ status = "parked" /\ stopRec = "kind2" /\ status' = "ready" /\ UNCHANGED stopRec

Approve == /\ status = "parked" /\ stopRec \in {"kind2", "missing2", "missing3"}
           /\ status' = "ready" /\ UNCHANGED stopRec

Drop == /\ status \in {"parked", "ready"} /\ status' = "dropped" /\ UNCHANGED stopRec

Next == Park \/ StopSign3 \/ Reset \/ Approve \/ Drop

TryAgainNeverResetsSign3 == [][(status = "parked" /\ status' = "ready") => ~Sign3]_vars
================================================================================
