---- MODULE ServerStartup ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Ports == {"5037", "explicit", "login"}
Init == s = [selection |-> "5037", login |-> "none", service |-> "off", requested |-> "none",
             phase |-> "idle", launch |-> "none", starts |-> <<>>, cause |-> <<>>, loginDone |-> FALSE]
PromptManual(port) ==
    /\ s.phase = "idle" /\ Len(s.starts) < 2
    /\ s' = [s EXCEPT !.phase = "pending", !.requested = port, !.launch = "manual"]
ConfigureLogin(status) ==
    /\ s.login = "none"
    /\ s' = [s EXCEPT !.login = "login", !.service = status]
DisableLogin ==
    /\ s.login # "none" /\ s' = [s EXCEPT !.login = "none", !.service = "off"]
Launch(event) ==
    /\ s.phase = "idle" /\ Len(s.starts) < 2 /\ ~s.loginDone
    /\ LET startup == event = "loginEvent" /\ s.service = "enabled" /\ s.login # "none"
       IN s' = [s EXCEPT !.requested = IF startup THEN s.login ELSE "none",
                         !.phase = IF startup THEN "pending" ELSE "noStart",
                         !.launch = event, !.loginDone = TRUE]
Start ==
    /\ s.phase = "pending"
    /\ s' = [s EXCEPT !.starts = Append(@, s.requested), !.cause = Append(@, s.launch), !.phase = "idle"]
Next == (\E p \in Ports : PromptManual(p)) \/ (\E status \in {"enabled", "approval"} : ConfigureLogin(status)) \/
        DisableLogin \/ (\E event \in {"loginEvent", "ordinary"} : Launch(event)) \/ Start
Spec == Init /\ [][Next]_s
StartupNeverChangesFinderSelection == s.selection = "5037"
OnlyApprovedLoginEventStartsItsSavedPort ==
    /\ \A i \in 1..Len(s.starts) :
         s.cause[i] \in {"manual", "loginEvent"} /\ (s.cause[i] = "loginEvent" => s.starts[i] = "login")
    /\ Cardinality({i \in 1..Len(s.cause) : s.cause[i] = "loginEvent"}) <= 1
NoManualStart == ~("manual" \in {s.cause[i] : i \in 1..Len(s.cause)})
NoConfiguredLoginStart == ~("loginEvent" \in {s.cause[i] : i \in 1..Len(s.cause)})
NoDisabledLoginNoOp == ~(s.launch = "loginEvent" /\ s.service = "off" /\ s.phase = "noStart")
====
