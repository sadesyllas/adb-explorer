---- MODULE LiveServerInventory ----
EXTENDS Naturals

VARIABLE s
Init ==
    s = [listeners |-> {"selected"}, displayed |-> {}, pending |-> "launch", running |-> "none",
         menu |-> "closed", opening |-> 0, openingScan |-> 0, count |-> 0, sample |-> {},
         selected |-> "selected", waited |-> FALSE, startedDuring |-> 0, exitedDuring |-> 0,
         addedDuring |-> 0, exitedAfterLiveAddition |-> FALSE, removedDuring |-> 0, dismissedScan |-> 0, completedDismissedScan |-> FALSE]

Open ==
    /\ s.menu = "closed" /\ s.opening < 2 /\ s.count < 4
    /\ s' = [s EXCEPT !.menu = "open", !.opening = @ + 1, !.pending = IF @ = "none" THEN "opening" ELSE @]

Dismiss ==
    /\ s.menu = "open"
    /\ s' = [s EXCEPT !.menu = "closed", !.waited = FALSE,
                       !.dismissedScan = IF s.running = "periodic" THEN s.count ELSE @]

IndependentStart ==
    /\ s.startedDuring = 0 /\ "other" \notin s.listeners
    /\ s' = [s EXCEPT !.listeners = @ \cup {"other"},
                       !.startedDuring = IF s.menu = "open" THEN s.opening ELSE 3]

IndependentExit ==
    /\ "other" \in s.listeners /\ s.exitedDuring = 0
    /\ s' = [s EXCEPT !.listeners = @ \ {"other"},
                       !.exitedDuring = IF s.menu = "open" THEN s.opening ELSE 3,
                       !.exitedAfterLiveAddition = s.menu = "open" /\ s.addedDuring = s.opening]

WaitAfterScan ==
    /\ s.menu = "open" /\ s.pending = "none" /\ s.running = "none" /\ ~s.waited
    /\ s' = [s EXCEPT !.waited = TRUE]

Poll ==
    /\ s.menu = "open" /\ s.pending = "none" /\ s.running = "none" /\ s.waited /\ s.count < 4
    /\ s' = [s EXCEPT !.pending = "periodic", !.waited = FALSE, !.openingScan = s.opening]

Begin ==
    /\ s.pending # "none" /\ s.running = "none" /\ s.count < 4
    /\ s' = [s EXCEPT !.running = s.pending, !.pending = "none", !.sample = s.listeners, !.count = @ + 1]

Finish ==
    /\ s.running # "none"
    /\ LET continuous == s.running = "periodic" /\ s.menu = "open" /\ s.openingScan = s.opening
       IN s' = [s EXCEPT !.running = "none", !.displayed = s.sample, !.waited = FALSE,
                         !.addedDuring = IF continuous /\ s.startedDuring = s.opening /\
                                              "other" \notin s.displayed /\ "other" \in s.sample THEN s.opening ELSE @,
                         !.removedDuring = IF continuous /\ s.exitedAfterLiveAddition /\ s.addedDuring = s.opening /\
                                                s.exitedDuring = s.opening /\ "other" \in s.displayed /\
                                                "other" \notin s.sample THEN s.opening ELSE @,
                         !.completedDismissedScan = @ \/ (s.menu = "closed" /\ s.dismissedScan = s.count)]

Next == Open \/ Dismiss \/ IndependentStart \/ IndependentExit \/ WaitAfterScan \/ Poll \/ Begin \/ Finish
Spec == Init /\ [][Next]_s
OnlyMenuSchedulesAPeriodicInventory == s.pending = "periodic" => s.openingScan \in 1..s.opening
DiscoveryLeavesSelectionIntact == s.selected = "selected"
NoLiveAddition == s.addedDuring = 0
NoLiveRemoval == s.removedDuring = 0
NoInFlightCompletionAfterDismiss == ~s.completedDismissedScan
====
