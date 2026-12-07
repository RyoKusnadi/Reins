------------------------------ MODULE JobBoard ------------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS Teammates, Jobs, MaxRestarts, PromotionThreshold

VARIABLES status, owner, restarts, speed, streak, autoMerged, undone

vars == <<status, owner, restarts, speed, streak, autoMerged, undone>>

Statuses == {"Inbox", "Ready", "Claimed", "Verified", "MergeQueue", "Done", "Parked"}
ActiveStatuses == {"Claimed", "Verified", "MergeQueue"}
Risks == {"Low", "High"}

JobRisk(j) == IF j = "j3" THEN "High" ELSE "Low"
JobArea(j) == IF j = "j3" THEN "a2" ELSE "a1"
JobDeps(j) == IF j = "j3" THEN {"j1"} ELSE {}

TypeOK ==
    /\ status \in [Jobs -> Statuses]
    /\ owner \in [Jobs -> SUBSET Teammates]
    /\ restarts \in [Jobs -> 0..MaxRestarts]
    /\ speed \in [Risks -> {1, 2}]
    /\ streak \in [Risks -> 0..PromotionThreshold]
    /\ autoMerged \subseteq Jobs
    /\ undone \in 0..1

Init ==
    /\ status = [j \in Jobs |-> IF JobDeps(j) = {} THEN "Ready" ELSE "Inbox"]
    /\ owner = [j \in Jobs |-> {}]
    /\ restarts = [j \in Jobs |-> 0]
    /\ speed = [r \in Risks |-> 1]
    /\ streak = [r \in Risks |-> 0]
    /\ autoMerged = {}
    /\ undone = 0

PromoteToReady(j) ==
    /\ status[j] = "Inbox"
    /\ \A d \in JobDeps(j) : status[d] = "Done"
    /\ status' = [status EXCEPT ![j] = "Ready"]
    /\ UNCHANGED <<owner, restarts, speed, streak, autoMerged, undone>>

Claim(t, j) ==
    /\ status[j] = "Ready"
    /\ owner[j] = {}
    /\ \A k \in Jobs : (k # j /\ status[k] \in ActiveStatuses) => JobArea(k) # JobArea(j)
    /\ status' = [status EXCEPT ![j] = "Claimed"]
    /\ owner' = [owner EXCEPT ![j] = {t}]
    /\ UNCHANGED <<restarts, speed, streak, autoMerged, undone>>

FinishBuild(j) ==
    /\ status[j] = "Claimed"
    /\ status' = [status EXCEPT ![j] = "Verified"]
    /\ UNCHANGED <<owner, restarts, speed, streak, autoMerged, undone>>

QueueMerge(j) ==
    /\ status[j] = "Verified"
    /\ status' = [status EXCEPT ![j] = "MergeQueue"]
    /\ UNCHANGED <<owner, restarts, speed, streak, autoMerged, undone>>

HumanMerge(j) ==
    /\ status[j] = "MergeQueue"
    /\ LET r == JobRisk(j)
           nextStreak == IF streak[r] < PromotionThreshold THEN streak[r] + 1 ELSE PromotionThreshold
       IN /\ status' = [status EXCEPT ![j] = "Done"]
          /\ owner' = [owner EXCEPT ![j] = {}]
          /\ streak' = [streak EXCEPT ![r] = nextStreak]
          /\ speed' = [speed EXCEPT ![r] = IF r # "High" /\ nextStreak = PromotionThreshold THEN 2 ELSE speed[r]]
    /\ UNCHANGED <<restarts, autoMerged, undone>>

AutoMerge(j) ==
    /\ status[j] = "MergeQueue"
    /\ JobRisk(j) # "High"
    /\ speed[JobRisk(j)] = 2
    /\ status' = [status EXCEPT ![j] = "Done"]
    /\ owner' = [owner EXCEPT ![j] = {}]
    /\ autoMerged' = autoMerged \cup {j}
    /\ UNCHANGED <<restarts, speed, streak, undone>>

UndoAutoMerge(j) ==
    /\ status[j] = "Done"
    /\ j \in autoMerged
    /\ undone = 0
    /\ LET r == JobRisk(j)
       IN /\ status' = [k \in Jobs |->
                IF k = j \/ j \in JobDeps(k) THEN "Parked" ELSE status[k]]
          /\ owner' = [k \in Jobs |->
                IF k = j \/ j \in JobDeps(k) THEN {} ELSE owner[k]]
          /\ autoMerged' = autoMerged \ {j}
          /\ speed' = [speed EXCEPT ![r] = 1]
          /\ streak' = [streak EXCEPT ![r] = 0]
          /\ undone' = 1
    /\ UNCHANGED <<restarts>>

RestartStuck(j) ==
    /\ status[j] = "Claimed"
    /\ restarts[j] < MaxRestarts
    /\ status' = [status EXCEPT ![j] = "Ready"]
    /\ owner' = [owner EXCEPT ![j] = {}]
    /\ restarts' = [restarts EXCEPT ![j] = restarts[j] + 1]
    /\ UNCHANGED <<speed, streak, autoMerged, undone>>

ParkJob(j) ==
    /\ status[j] = "Claimed"
    /\ restarts[j] = MaxRestarts
    /\ status' = [status EXCEPT ![j] = "Parked"]
    /\ owner' = [owner EXCEPT ![j] = {}]
    /\ UNCHANGED <<restarts, speed, streak, autoMerged, undone>>

Next ==
    \/ \E j \in Jobs :
        \/ PromoteToReady(j)
        \/ FinishBuild(j)
        \/ QueueMerge(j)
        \/ HumanMerge(j)
        \/ AutoMerge(j)
        \/ UndoAutoMerge(j)
        \/ RestartStuck(j)
        \/ ParkJob(j)
    \/ \E t \in Teammates, j \in Jobs : Claim(t, j)

Progress ==
    \A j \in Jobs :
        /\ WF_vars(PromoteToReady(j))
        /\ WF_vars(\E t \in Teammates : Claim(t, j))
        /\ WF_vars(FinishBuild(j))
        /\ WF_vars(QueueMerge(j))
        /\ WF_vars(HumanMerge(j))
        /\ WF_vars(AutoMerge(j))
        /\ WF_vars(ParkJob(j))

Spec == Init /\ [][Next]_vars /\ Progress

NoTwoOwners == \A j \in Jobs : Cardinality(owner[j]) <= 1

NoOverlappingActiveAreas ==
    \A j, k \in Jobs : (j # k /\ status[j] \in ActiveStatuses /\ status[k] \in ActiveStatuses) => JobArea(j) # JobArea(k)

DepsBeforeReady ==
    \A j \in Jobs : (status[j] \notin {"Inbox", "Parked"}) => (\A d \in JobDeps(j) : status[d] = "Done")

HighRiskNeverAutoMerges ==
    /\ speed["High"] = 1
    /\ \A j \in autoMerged : JobRisk(j) # "High"

BoundedRestarts == \A j \in Jobs : restarts[j] <= MaxRestarts

EventualProgress ==
    \A j \in Jobs : <>(status[j] \in {"Done", "Parked"} \/ \E d \in JobDeps(j) : status[d] = "Parked")
=============================================================================
