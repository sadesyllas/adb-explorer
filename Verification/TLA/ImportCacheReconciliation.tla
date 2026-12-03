---- MODULE ImportCacheReconciliation ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Init == s = [remote |-> "partial", cache |-> "absent", sibling |-> "old", listing |-> "idle",
             sampled |-> "none", rechecked |-> "none", lookup |-> "idle", earlier |-> "none",
             ack |-> "pending", protected |-> FALSE, followUp |-> FALSE, regressed |-> FALSE]
SampleListing ==
    /\ s.listing = "idle"
    /\ s' = [s EXCEPT !.listing = "sampled", !.sampled = s.remote]
ProgressImport ==
    /\ s.remote = "partial" /\ s' = [s EXCEPT !.remote = "complete"]
PhoneEdit ==
    /\ s.remote = "complete" /\ s' = [s EXCEPT !.remote = "edited"]
PublishBeforeAck ==
    /\ s.listing = "sampled" /\ s.ack = "pending"
    /\ s' = [s EXCEPT !.cache = s.sampled, !.sibling = "new", !.listing = "published"]
InstallConfirmation ==
    /\ s.remote \in {"complete", "edited"} /\ s.ack = "pending"
    /\ IF s.cache = "absent" \/ s.cache = "complete"
       THEN s' = [s EXCEPT !.ack = "success", !.cache = "complete"]
       ELSE s' = [s EXCEPT !.ack = "rechecking", !.earlier = s.cache]
SelectConfirmation ==
    /\ s.ack = "rechecking"
    /\ LET matching == s.remote = "complete" /\ s.cache = s.earlier
       IN s' = [s EXCEPT !.ack = IF matching THEN "success" ELSE "unconfirmed",
                         !.cache = IF s.cache = s.earlier THEN s.remote ELSE s.cache]
StartDelayedRecheck ==
    /\ s.ack = "success" /\ s.listing = "sampled"
    /\ s' = [s EXCEPT !.listing = "heldRecheck", !.rechecked = s.remote]
IndependentLookup ==
    /\ s.ack \in {"rechecking", "success"} /\ s.remote = "edited" /\ s.lookup = "idle"
    /\ s' = [s EXCEPT !.cache = "edited", !.lookup = "published", !.protected = TRUE]
FinishDelayedRecheck ==
    /\ s.listing = "heldRecheck"
    /\ LET result == IF s.protected THEN s.cache ELSE s.rechecked
       IN s' = [s EXCEPT !.listing = "reconciled", !.cache = result, !.sibling = "new",
                         !.followUp = s.protected, !.regressed = s.protected /\ result # "edited"]
Next == SampleListing \/ ProgressImport \/ PhoneEdit \/ PublishBeforeAck \/ InstallConfirmation \/
        SelectConfirmation \/ StartDelayedRecheck \/ IndependentLookup \/ FinishDelayedRecheck
Spec == Init /\ [][Next]_s
SuccessNeverPublishesPartialMetadata ==
    s.ack = "success" => s.cache \in {"complete", "edited"}
SupersededRecheckDoesNotRegressCache == ~s.regressed
IndependentSiblingSurvivesPublication == s.listing \in {"reconciled", "published"} => s.sibling = "new"
NoEarlyPartialListingThenSuccess == ~(s.sampled = "partial" /\ s.listing = "published" /\ s.ack = "success")
NoDelayedPartialObservationReconciled ==
    ~(s.sampled = "partial" /\ s.listing = "reconciled" /\ s.cache = "complete")
NoNewerEvidenceAndFollowUp ==
    ~(s.rechecked = "complete" /\ s.listing = "reconciled" /\ s.cache = "edited" /\ s.followUp)
====
