---------------------------- MODULE BoardSteal ------------------------------
(* A teammate takes a job without checking it is free, so a second take *)
(* replaces the first owner. Only a human should hand a job back.       *)
EXTENDS Naturals, FiniteSets

CONSTANTS Teammates, Jobs

VARIABLES owners

TypeOK == owners \in [Jobs -> SUBSET Teammates]

Init == owners = [j \in Jobs |-> {}]

Take(t, j) ==
    /\ owners' = [owners EXCEPT ![j] = {t}]

HandBack(j) ==
    /\ owners[j] # {}
    /\ owners' = [owners EXCEPT ![j] = {}]

Next == \/ \E t \in Teammates, j \in Jobs : Take(t, j)
        \/ \E j \in Jobs : HandBack(j)

NoTwoOwners == \A j \in Jobs : Cardinality(owners[j]) <= 1

OwnerStays == [][\A j \in Jobs : owners[j] # {} => owners'[j] \in {owners[j], {}}]_owners
=============================================================================
