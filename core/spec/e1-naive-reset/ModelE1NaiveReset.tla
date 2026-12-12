-------------------------- MODULE ModelE1NaiveReset --------------------------
(* Try again as first built: it refuses only a state file that says       *)
(* stop_kind 3. An old file with no stop_kind, or no file at all, passes. *)
(* The real stop may still be sign 3. Expected to FAIL.                   *)
EXTENDS Naturals

VARIABLES status, stopRec

vars == <<status, stopRec>>

Sign3 == stopRec \in {"kind3", "legacy3", "missing3"}

TypeOK == /\ status \in {"ready", "parked", "dropped"}
          /\ stopRec \in {"none", "kind2", "kind3", "legacy2", "legacy3", "missing2", "missing3"}

Init == status = "ready" /\ stopRec = "none"

Park == /\ status = "ready" /\ status' = "parked" /\ stopRec' \in {"kind2", "legacy2", "missing2"}

StopSign3 == /\ status = "ready" /\ status' = "parked" /\ stopRec' \in {"kind3", "legacy3", "missing3"}

Reset == /\ status = "parked" /\ stopRec # "kind3" /\ status' = "ready" /\ UNCHANGED stopRec

Drop == /\ status \in {"parked", "ready"} /\ status' = "dropped" /\ UNCHANGED stopRec

Next == Park \/ StopSign3 \/ Reset \/ Drop

TryAgainNeverResetsSign3 == [][(status = "parked" /\ status' = "ready") => ~Sign3]_vars
================================================================================
