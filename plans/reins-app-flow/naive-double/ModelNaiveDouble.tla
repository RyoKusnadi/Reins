------------------------------ MODULE ModelNaiveDouble ------------------------------
(* Today's design, no guard. One job. The Merge button checks, runs git     *)
(* merge on main, then record-merge, as three separate steps. The queue and *)
(* night-run enqueue, then merge in one step under the board lock.          *)
EXTENDS Naturals

CONSTANTS Queuers

VARIABLES status, live, lockOk, btn

vars == <<status, live, lockOk, btn>>

TypeOK == /\ status \in {"verified", "merge_queue", "done", "parked"}
          /\ live \in 0..3
          /\ lockOk \in BOOLEAN
          /\ btn \in {"idle", "checked", "merged"}

Init == /\ status = "verified" /\ live = 0 /\ lockOk = TRUE /\ btn = "idle"

ButtonCheck == /\ btn = "idle" /\ status = "verified" /\ lockOk
               /\ btn' = "checked" /\ UNCHANGED <<status, live, lockOk>>

ButtonGit == /\ btn = "checked"
             /\ live' = live + 1 /\ btn' = "merged"
             /\ UNCHANGED <<status, lockOk>>

ButtonRecord == /\ btn = "merged"
                /\ status' = IF status = "done" THEN status ELSE "done"
                /\ btn' = "idle" /\ UNCHANGED <<live, lockOk>>

Enqueue(q) == /\ status = "verified"
              /\ status' = "merge_queue" /\ UNCHANGED <<live, lockOk, btn>>

QueueGit(q) == /\ status = "merge_queue" /\ lockOk
               /\ status' = "done" /\ live' = live + 1
               /\ UNCHANGED <<lockOk, btn>>

QueueSkip(q) == /\ status = "merge_queue"
                /\ status' = "verified" /\ UNCHANGED <<live, lockOk, btn>>

Undo == /\ status = "done"
        /\ status' = "parked" /\ live' = 0 /\ UNCHANGED <<lockOk, btn>>

Reverify == /\ status = "parked"
            /\ status' = "verified" /\ lockOk' = TRUE /\ UNCHANGED <<live, btn>>

BreakLock == /\ lockOk /\ status # "done"
             /\ lockOk' = FALSE /\ UNCHANGED <<status, live, btn>>

Relock == /\ ~lockOk /\ status = "verified"
          /\ lockOk' = TRUE /\ UNCHANGED <<status, live, btn>>

Next == \/ ButtonCheck \/ ButtonGit \/ ButtonRecord
        \/ \E q \in Queuers : Enqueue(q) \/ QueueGit(q) \/ QueueSkip(q)
        \/ Undo \/ Reverify \/ BreakLock \/ Relock

MergedAtMostOnce == live <= 1
StatusMatchesMain == /\ status = "done" => live = 1
                     /\ status = "parked" => live = 0
                     /\ (status \in {"verified", "merge_queue"} /\ btn # "merged") => live = 0

ButtonMergesOnlyWhenSafe ==
    [][ButtonGit => (status = "verified" /\ lockOk)]_vars
QueueNeverTakesButtonsJob ==
    [][(\E q \in Queuers : QueueGit(q)) => btn = "idle"]_vars
ButtonNeverTakesQueuedJob ==
    [][ButtonGit => status # "merge_queue"]_vars
================================================================================
