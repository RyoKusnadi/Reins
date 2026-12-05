---------------------------- MODULE BoardFixed -----------------------------
(* A teammate takes a free job in one step: the board checks the job is   *)
(* still free and marks the owner at once. Only a human hands a job back. *)
EXTENDS Naturals, FiniteSets

CONSTANTS Teammates, Jobs

VARIABLES owners

TypeOK == owners \in [Jobs -> SUBSET Teammates]

Init == owners = [j \in Jobs |-> {}]

Take(t, j) ==
    /\ owners[j] = {}
    /\ owners' = [owners EXCEPT ![j] = {t}]

HandBack(j) ==
    /\ owners[j] # {}
    /\ owners' = [owners EXCEPT ![j] = {}]

Next == \/ \E t \in Teammates, j \in Jobs : Take(t, j)
        \/ \E j \in Jobs : HandBack(j)

NoTwoOwners == \A j \in Jobs : Cardinality(owners[j]) <= 1

OwnerStays == [][\A j \in Jobs : owners[j] # {} => owners'[j] \in {owners[j], {}}]_owners
=============================================================================
