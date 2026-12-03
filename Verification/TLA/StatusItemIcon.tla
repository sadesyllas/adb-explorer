---- MODULE StatusItemIcon ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Init == \E trial \in BOOLEAN, thickness \in {16, 22} :
    s = [trial |-> trial, thickness |-> thickness, phase |-> "uninstalled", symbol |-> "none",
         title |-> "none", points |-> 0, tint |-> "none", toggles |-> 0, finder |-> FALSE]
Install ==
    /\ s.phase = "uninstalled"
    /\ s' = [s EXCEPT !.phase = "closed", !.symbol = IF s.trial THEN "trialTools" ELSE "BrassScout",
                       !.title = IF s.trial THEN "ADB Explorer Trial" ELSE "ADB Explorer",
                       !.points = IF s.trial THEN 0 ELSE IF s.thickness < 18 THEN s.thickness ELSE 18,
                       !.tint = "nativeTemplate"]
Toggle ==
    /\ s.phase \in {"closed", "open"} /\ s.toggles < 3
    /\ s' = [s EXCEPT !.phase = IF @ = "closed" THEN "open" ELSE "closed", !.toggles = @ + 1]
OpenFinder ==
    /\ s.phase = "open" /\ ~s.finder /\ s' = [s EXCEPT !.finder = TRUE]
Next == Install \/ Toggle \/ OpenFinder
Spec == Init /\ [][Next]_s
RegularStatusItemUsesSizedTemplate ==
    (~s.trial /\ s.phase # "uninstalled") => s.symbol = "BrassScout" /\ s.tint = "nativeTemplate" /\
        s.points \in 1..18 /\ s.points <= s.thickness /\ s.title = "ADB Explorer"
FinderActionThroughPanel == s.finder => s.toggles > 0
NoRegularStatusFinderAction == ~(~s.trial /\ s.finder)
NoRegularMenuReopen == ~(~s.trial /\ s.toggles = 3 /\ s.phase = "open")
====
