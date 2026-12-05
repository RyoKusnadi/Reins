---------------------------- MODULE BoardBuggy ----------------------------
(* A teammate looks for a free job, then takes it in a second step.       *)
(* Between the two, another teammate can take the same job.               *)
EXTENDS Naturals, FiniteSets

CONSTANTS Teammates, Jobs, Nothing

VARIABLES owners, eyeing

TypeOK ==
    /\ owners \in [Jobs -> SUBSET Teammates]
    /\ eyeing \in [Teammates -> Jobs \cup {Nothing}]

Init ==
    /\ owners = [j \in Jobs |-> {}]
    /\ eyeing = [t \in Teammates |-> Nothing]

Look(t, j) ==
    /\ eyeing[t] = Nothing
    /\ owners[j] = {}
    /\ eyeing' = [eyeing EXCEPT ![t] = j]
    /\ UNCHANGED owners

Take(t) ==
    /\ eyeing[t] # Nothing
    /\ owners' = [owners EXCEPT ![eyeing[t]] = @ \cup {t}]
    /\ eyeing' = [eyeing EXCEPT ![t] = Nothing]

Next == \E t \in Teammates : Take(t) \/ \E j \in Jobs : Look(t, j)

NoTwoOwners == \A j \in Jobs : Cardinality(owners[j]) <= 1
=============================================================================
