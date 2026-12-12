-------------------------- MODULE ModelE1NaiveReset --------------------------
(* Try again with no sign check: it resets any parked job, including one   *)
(* the autopilot stopped at sign 3. Expected to FAIL.                       *)
EXTENDS Naturals

VARIABLES status, sign3

vars == <<status, sign3>>

TypeOK == /\ status \in {"ready", "parked", "dropped"}
          /\ sign3 \in BOOLEAN

Init == status = "ready" /\ sign3 = FALSE

Park == /\ status = "ready" /\ status' = "parked" /\ UNCHANGED sign3

StopSign3 == /\ status = "ready" /\ status' = "parked" /\ sign3' = TRUE

Reset == /\ status = "parked" /\ status' = "ready" /\ UNCHANGED sign3

Drop == /\ status \in {"parked", "ready"} /\ status' = "dropped" /\ UNCHANGED sign3

Next == Park \/ StopSign3 \/ Reset \/ Drop

TryAgainNeverResetsSign3 == [][Reset => ~sign3]_vars
================================================================================
