---- MODULE MenuKeyboard ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Controls == <<"start", "select", "restart", "stop", "openFinder", "refresh", "stopOnQuit", "quit", "unregister">>
WithoutRow == <<"start", "openFinder", "refresh", "stopOnQuit", "quit", "unregister">>
Enabled == IF s.hasRow THEN Controls ELSE WithoutRow
ControlNames == [start |-> "Start ADB", select |-> "Use port 15001 for Finder",
                 restart |-> "Restart ADB automatically on port 15001", stop |-> "Stop ADB on port 15001",
                 openFinder |-> "Open in Finder", refresh |-> "Refresh Android Devices",
                 stopOnQuit |-> "Stop ADB servers when quitting", quit |-> "Quit",
                 unregister |-> "Unregister and Quit…"]
Init == \E engine \in {"native", "compatibility"}, hasRow \in BOOLEAN :
    s = [engine |-> engine, hasRow |-> hasRow, panel |-> "closed", focus |-> 0, tabs |-> 0,
         invoked |-> "none", name |-> "", back |-> FALSE, checked |-> FALSE]
Open == /\ s.panel = "closed" /\ s.tabs < 10
        /\ s' = [s EXCEPT !.panel = "open", !.focus = 0]
Tab(back) ==
    /\ s.panel = "open" /\ s.tabs < 10
    /\ LET count == Len(Enabled)
           next == IF s.focus = 0 THEN IF back THEN count ELSE 1
                   ELSE IF back THEN ((s.focus + count - 2) % count) + 1 ELSE (s.focus % count) + 1
       IN s' = [s EXCEPT !.focus = next, !.tabs = @ + 1, !.back = back]
Press ==
    /\ s.panel = "open" /\ s.focus > 0 /\ s.invoked = "none"
    /\ LET control == Enabled[s.focus]
       IN s' = [s EXCEPT !.invoked = control, !.name = ControlNames[control], !.checked = (control = "stopOnQuit")]
Dismiss == /\ s.panel = "open" /\ s' = [s EXCEPT !.panel = "closed", !.focus = 0]
Next == Open \/ (\E back \in BOOLEAN : Tab(back)) \/ Press \/ Dismiss
Spec == Init /\ [][Next]_s
FocusUsesVisibleEnabledControls == (s.focus # 0) => s.panel = "open" /\ s.focus \in 1..Len(Enabled)
KeyboardInvokesTheNamedAction ==
    s.invoked # "none" => s.name = ControlNames[s.invoked] /\
        (\E i \in 1..Len(Enabled) : Enabled[i] = s.invoked)
NoCompatibilityFinderAction == ~(s.engine = "compatibility" /\ s.invoked = "openFinder")
NoReverseTabIntoFinalControl == ~(s.back /\ s.tabs = 1 /\ s.focus = Len(Enabled))
NoOpeningWithNoFocus == ~(s.panel = "open" /\ s.tabs = 0 /\ s.focus = 0)
QuitCheckboxReflectsItsActivation == s.checked <=> s.invoked = "stopOnQuit"
NoQuitCheckboxActivation == ~s.checked
NoUnregisterActivation == s.invoked # "unregister"
====
