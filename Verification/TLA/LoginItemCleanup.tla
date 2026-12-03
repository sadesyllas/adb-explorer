---- MODULE LoginItemCleanup ----
VARIABLE s

Absent == {"notRegistered", "notFound"}
Registered == {"enabled", "requiresApproval"}
Statuses == Absent \cup Registered

Init ==
    \E initial \in Statuses, typedDomain \in BOOLEAN :
        s = [initial |-> initial, final |-> initial, typedDomain |-> typedDomain,
             phase |-> "checking", attempted |-> FALSE, portSaved |-> TRUE, outcome |-> "none"]

SkipAbsent ==
    /\ s.phase = "checking" /\ s.initial \in Absent
    /\ s' = [s EXCEPT !.phase = "ready", !.portSaved = FALSE]

RequestUnregister ==
    /\ s.phase = "checking" /\ s.initial \in Registered
    /\ s' = [s EXCEPT !.phase = "unregistering", !.attempted = TRUE]

Finish(outcome, final) ==
    /\ s.phase = "unregistering"
    /\ LET absent == outcome = "success" \/ final = "notRegistered" \/
                         (outcome = "SMJobNotFound" /\ s.typedDomain /\ final = "notFound")
       IN s' = [s EXCEPT !.phase = IF absent THEN "ready" ELSE "failed",
                          !.outcome = outcome, !.final = final, !.portSaved = ~absent]

RemoveFinderDomain ==
    /\ s.phase = "ready"
    /\ s' = [s EXCEPT !.phase = "finished"]

Next == SkipAbsent \/ RequestUnregister \/ RemoveFinderDomain \/
        (\E outcome \in {"success", "denied", "SMJobNotFound", "otherError"}, final \in Statuses :
            Finish(outcome, final))

Spec == Init /\ [][Next]_s

AbsentMakesNoRemovalRequest ==
    s.initial \in Absent => ~s.attempted
CurrentRegistrationRetainsItsPortOnError ==
    s.attempted /\ s.outcome \notin {"none", "success"} /\ s.final \in Registered =>
        s.phase = "failed" /\ s.portSaved
UnverifiedDenialCannotProceed ==
    s.attempted /\ s.outcome = "denied" /\ s.final # "notRegistered" =>
        s.phase = "failed" /\ s.portSaved
FinderCleanupRequiresPortCleared == s.phase = "finished" => ~s.portSaved

NoFreshMissingRecordCleanup ==
    ~(s.initial = "notFound" /\ s.phase = "finished" /\ ~s.attempted)
NoReconciledConcurrentRemoval ==
    ~(s.attempted /\ s.outcome = "SMJobNotFound" /\ s.final = "notFound" /\ s.phase = "finished")
NoDeniedActiveItem ==
    ~(s.attempted /\ s.outcome = "denied" /\ s.final \in Registered /\ s.phase = "failed")
====
