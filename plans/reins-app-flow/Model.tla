-------------------------------- MODULE Model ---------------------------------
(* Guarded design. One job. Every claim is one step under the board lock:  *)
(* status verified -> merging, with merging_by set. The button and the     *)
(* queue (and night-run, which calls the queue) both take it. The queue    *)
(* holds the board lock for its whole run, so its run is one step.         *)
EXTENDS Naturals

CONSTANTS Queuers

VARIABLES status, by, live, lockOk, btn

vars == <<status, by, live, lockOk, btn>>

TypeOK == /\ status \in {"verified", "merge_queue", "merging", "done", "parked"}
          /\ by \in {"none", "button"}
          /\ live \in 0..3
          /\ lockOk \in BOOLEAN
          /\ btn \in {"idle", "claimed", "merged"}

Init == /\ status = "verified" /\ by = "none" /\ live = 0
        /\ lockOk = TRUE /\ btn = "idle"

ButtonClaim == /\ btn = "idle" /\ status = "verified" /\ lockOk
               /\ status' = "merging" /\ by' = "button" /\ btn' = "claimed"
               /\ UNCHANGED <<live, lockOk>>

ButtonGit == /\ btn = "claimed" /\ status = "merging" /\ by = "button" /\ lockOk
             /\ live' = live + 1 /\ btn' = "merged"
             /\ UNCHANGED <<status, by, lockOk>>

ButtonGitFails == /\ btn = "claimed" /\ status = "merging" /\ by = "button"
                  /\ status' = "verified" /\ by' = "none" /\ btn' = "idle"
                  /\ UNCHANGED <<live, lockOk>>

ButtonRecord == /\ btn = "merged" /\ status = "merging" /\ by = "button"
                /\ status' = "done" /\ by' = "none" /\ btn' = "idle"
                /\ UNCHANGED <<live, lockOk>>

Enqueue(q) == /\ status = "verified"
              /\ status' = "merge_queue" /\ UNCHANGED <<by, live, lockOk, btn>>

QueueGit(q) == /\ status = "merge_queue" /\ lockOk
               /\ status' = "done" /\ live' = live + 1
               /\ UNCHANGED <<by, lockOk, btn>>

QueueSkip(q) == /\ status = "merge_queue"
                /\ status' = "verified" /\ UNCHANGED <<by, live, lockOk, btn>>

Undo == /\ status = "done"
        /\ status' = "parked" /\ live' = 0 /\ UNCHANGED <<by, lockOk, btn>>

Reverify == /\ status = "parked"
            /\ status' = "verified" /\ lockOk' = TRUE /\ UNCHANGED <<by, live, btn>>

(* Plan edits and lock-job refuse while the job is merging. *)
BreakLock == /\ lockOk /\ status \notin {"done", "merging"}
             /\ lockOk' = FALSE /\ UNCHANGED <<status, by, live, btn>>

Relock == /\ ~lockOk /\ status = "verified"
          /\ lockOk' = TRUE /\ UNCHANGED <<status, by, live, btn>>

Next == \/ ButtonClaim \/ ButtonGit \/ ButtonGitFails \/ ButtonRecord
        \/ \E q \in Queuers : Enqueue(q) \/ QueueGit(q) \/ QueueSkip(q)
        \/ Undo \/ Reverify \/ BreakLock \/ Relock

MergedAtMostOnce == live <= 1
StatusMatchesMain == /\ status = "done" => live = 1
                     /\ status = "parked" => live = 0
                     /\ status \in {"verified", "merge_queue"} => live = 0
                     /\ (status = "merging" /\ btn # "merged") => live = 0
ClaimIsOwned == (status = "merging") <=> (by # "none")

ButtonMergesOnlyWhenSafe ==
    [][ButtonGit => (status = "merging" /\ by = "button" /\ lockOk)]_vars
QueueNeverTakesButtonsJob ==
    [][(\E q \in Queuers : QueueGit(q)) => btn = "idle"]_vars
ButtonNeverTakesQueuedJob ==
    [][ButtonGit => status # "merge_queue"]_vars
================================================================================
