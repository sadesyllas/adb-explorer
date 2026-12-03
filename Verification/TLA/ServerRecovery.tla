---- MODULE ServerRecovery ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Ports == {"default", "other"}
Init == s = [selected |-> "none", enabled |-> {}, available |-> {}, origin |-> "none",
             generation |-> 0, active |-> "none", backoff |-> "none", quit |-> FALSE,
             lastStart |-> "none", attempts |-> 0, defaulted |-> FALSE, quitDuringDelay |-> FALSE]
Select(port) ==
    /\ ~s.quit /\ port # s.selected /\ s.generation < 3
    /\ s' = [s EXCEPT !.selected = port, !.generation = @ + 1, !.active = "none", !.backoff = "none"]
Toggle(port) ==
    /\ ~s.quit /\ s.selected # "none"
    /\ s' = [s EXCEPT !.enabled = IF port \in @ THEN @ \ {port} ELSE @ \cup {port},
                       !.active = IF @ = port THEN "none" ELSE @,
                       !.backoff = IF @ = port THEN "none" ELSE @]
EnableDefault ==
    /\ ~s.quit /\ s.selected = "none" /\ s.available = {}
    /\ s' = [s EXCEPT !.selected = "default", !.enabled = {"default"},
                       !.defaulted = TRUE, !.generation = @ + 1]
DispatchRecovery ==
    /\ ~s.quit /\ s.selected \in s.enabled \ s.available
    /\ s.active = "none" /\ s.backoff = "none" /\ s.attempts < 3
    /\ s' = [s EXCEPT !.active = s.selected, !.origin = s.selected, !.attempts = @ + 1,
                       !.lastStart = s.selected]
Complete(success) ==
    /\ s.active # "none"
    /\ s' = [s EXCEPT !.active = "none",
                       !.available = IF success THEN @ \cup {s.active} ELSE @,
                       !.backoff = IF success THEN "none" ELSE s.active]
DelayElapsed == /\ s.backoff # "none" /\ s' = [s EXCEPT !.backoff = "none"]
Quit ==
    /\ ~s.quit /\ s' = [s EXCEPT !.quit = TRUE, !.enabled = {}, !.backoff = "none", !.active = "none",
                       !.quitDuringDelay = s.backoff # "none"]
Next == (\E p \in Ports : Select(p) \/ Toggle(p)) \/ EnableDefault \/ DispatchRecovery \/
        (\E result \in BOOLEAN : Complete(result)) \/ DelayElapsed \/ Quit
Spec == Init /\ [][Next]_s
OnlyCurrentEnabledPortHasRecovery ==
    \A p \in {s.active, s.backoff} \ {"none"} : p = s.selected /\ p \in s.enabled /\ ~s.quit
QuitDrainsRecovery == s.quit => s.enabled = {} /\ s.active = "none" /\ s.backoff = "none"
NoDefaultRecovery == ~(s.defaulted /\ s.lastStart = "default")
NoSwitchDuringRecovery == ~(s.generation > 1 /\ s.selected # s.origin /\ s.origin # "none" /\ s.active = "none")
NoQuitDuringBackoff ==
    ~s.quitDuringDelay
====
