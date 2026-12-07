------------------------------ MODULE NightRun ------------------------------
EXTENDS Naturals

CONSTANTS WeeklyReserve, FiveHrReserve, MaxWaves, CostPerWave

VARIABLES
    phase,
    weekly,
    five_hr,
    last_launch_weekly,
    last_launch_five_hr,
    waves,
    pending_ready,
    stop_reason,
    brief_written

vars == <<phase, weekly, five_hr, last_launch_weekly, last_launch_five_hr, waves, pending_ready, stop_reason, brief_written>>

Phases == {"Idle", "Running", "Briefed", "Done"}
StopReasons == {"none", "reserve", "done", "max_waves"}

TypeOK ==
    /\ phase \in Phases
    /\ weekly \in 0..10
    /\ five_hr \in 0..10
    /\ last_launch_weekly \in 0..10
    /\ last_launch_five_hr \in 0..10
    /\ waves \in 0..MaxWaves
    /\ pending_ready \in 0..MaxWaves
    /\ stop_reason \in StopReasons
    /\ brief_written \in BOOLEAN

ReserveNeverBreached ==
    /\ weekly >= 0
    /\ five_hr >= 0
    /\ (waves > 0 => (last_launch_weekly > WeeklyReserve /\ last_launch_five_hr > FiveHrReserve))

BriefWrittenOnStop ==
    phase = "Done" => brief_written

Init ==
    /\ phase = "Idle"
    /\ weekly \in {3, 6, 10}
    /\ five_hr \in {2, 5, 10}
    /\ last_launch_weekly = 10
    /\ last_launch_five_hr = 10
    /\ waves = 0
    /\ pending_ready \in 1..MaxWaves
    /\ stop_reason = "none"
    /\ brief_written = FALSE

StartNight ==
    /\ phase = "Idle"
    /\ phase' = "Running"
    /\ UNCHANGED <<weekly, five_hr, last_launch_weekly, last_launch_five_hr, waves, pending_ready, stop_reason, brief_written>>

LaunchWave ==
    /\ phase = "Running"
    /\ waves < MaxWaves
    /\ pending_ready > 0
    /\ weekly > WeeklyReserve
    /\ five_hr > FiveHrReserve
    /\ last_launch_weekly' = weekly
    /\ last_launch_five_hr' = five_hr
    /\ weekly' = IF weekly >= CostPerWave THEN weekly - CostPerWave ELSE 0
    /\ five_hr' = IF five_hr >= CostPerWave THEN five_hr - CostPerWave ELSE 0
    /\ waves' = waves + 1
    /\ pending_ready' = pending_ready - 1
    /\ UNCHANGED <<phase, stop_reason, brief_written>>

StopOnReserve ==
    /\ phase = "Running"
    /\ (weekly <= WeeklyReserve \/ five_hr <= FiveHrReserve)
    /\ phase' = "Briefed"
    /\ stop_reason' = "reserve"
    /\ UNCHANGED <<weekly, five_hr, last_launch_weekly, last_launch_five_hr, waves, pending_ready, brief_written>>

StopOnMaxWaves ==
    /\ phase = "Running"
    /\ waves = MaxWaves
    /\ pending_ready > 0
    /\ weekly > WeeklyReserve
    /\ five_hr > FiveHrReserve
    /\ phase' = "Briefed"
    /\ stop_reason' = "max_waves"
    /\ UNCHANGED <<weekly, five_hr, last_launch_weekly, last_launch_five_hr, waves, pending_ready, brief_written>>

FinishWork ==
    /\ phase = "Running"
    /\ pending_ready = 0
    /\ weekly > WeeklyReserve
    /\ five_hr > FiveHrReserve
    /\ phase' = "Briefed"
    /\ stop_reason' = "done"
    /\ UNCHANGED <<weekly, five_hr, last_launch_weekly, last_launch_five_hr, waves, pending_ready, brief_written>>

WriteBrief ==
    /\ phase = "Briefed"
    /\ ~brief_written
    /\ brief_written' = TRUE
    /\ UNCHANGED <<phase, weekly, five_hr, last_launch_weekly, last_launch_five_hr, waves, pending_ready, stop_reason>>

CloseNight ==
    /\ phase = "Briefed"
    /\ brief_written
    /\ phase' = "Done"
    /\ UNCHANGED <<weekly, five_hr, last_launch_weekly, last_launch_five_hr, waves, pending_ready, stop_reason, brief_written>>

Next ==
    \/ StartNight
    \/ LaunchWave
    \/ StopOnReserve
    \/ StopOnMaxWaves
    \/ FinishWork
    \/ WriteBrief
    \/ CloseNight

Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

EventualNightEnd == <>(phase = "Done")
=============================================================================
