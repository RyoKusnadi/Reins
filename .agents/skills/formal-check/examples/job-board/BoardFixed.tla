---------------------------- MODULE BoardFixed -----------------------------
(* A teammate takes a free job in one step: the board checks the job is   *)
(* still free and marks the owner at once.                                *)
EXTENDS Naturals, FiniteSets

CONSTANTS Teammates, Jobs

VARIABLES owners

TypeOK == owners \in [Jobs -> SUBSET Teammates]

Init == owners = [j \in Jobs |-> {}]

Take(t, j) ==
    /\ owners[j] = {}
    /\ owners' = [owners EXCEPT ![j] = {t}]

Next == \E t \in Teammates, j \in Jobs : Take(t, j)

NoTwoOwners == \A j \in Jobs : Cardinality(owners[j]) <= 1
=============================================================================
