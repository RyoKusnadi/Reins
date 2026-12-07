--------------------------- MODULE JobBoardBuggy ----------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS Teammates, Jobs

VARIABLES checked, owner

Init ==
    /\ checked = [j \in Jobs |-> {}]
    /\ owner = [j \in Jobs |-> {}]

CheckFree(t, j) ==
    /\ owner[j] = {}
    /\ checked' = [checked EXCEPT ![j] = checked[j] \cup {t}]
    /\ UNCHANGED owner

AssignOwner(t, j) ==
    /\ t \in checked[j]
    /\ owner' = [owner EXCEPT ![j] = owner[j] \cup {t}]
    /\ UNCHANGED checked

Next == \E t \in Teammates, j \in Jobs : CheckFree(t, j) \/ AssignOwner(t, j)

NoTwoOwners == \A j \in Jobs : Cardinality(owner[j]) <= 1
=============================================================================
