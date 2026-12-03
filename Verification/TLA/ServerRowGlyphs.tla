---- MODULE ServerRowGlyphs ----
EXTENDS Naturals

CONSTANTS Ports, RowGlyphPoints, ControlWidth, ControlHeight, RowHeight

VARIABLE s

Controls == {"select", "restart", "stop"}
NoFocus == [port |-> 0, control |-> "none"]
Other(A) == Ports \ {A}

Glyph(port, control, selected, restarts) ==
    CASE control = "select" -> IF port = selected THEN "checkmark.circle.fill" ELSE "circle"
      [] control = "restart" -> IF port \in restarts THEN "repeat.circle.fill" ELSE "repeat.circle"
      [] OTHER -> "stop.circle"

RowControl(port, control, selected, restarts, disabled) ==
    [port |-> port, action |-> control, symbol |-> Glyph(port, control, selected, restarts),
     points |-> RowGlyphPoints, width |-> ControlWidth, height |-> ControlHeight,
     isCurrent |-> control = "select" /\ selected = port,
     isOn |-> control = "restart" /\ port \in restarts, enabled |-> ~disabled]

Reference == [font |-> "callout", width |-> ControlWidth, height |-> ControlHeight]

Snapshot(ports, selected, restarts, stopping) ==
    [rows |-> [p \in ports |-> [c \in Controls |-> RowControl(p, c, selected, restarts, p \in stopping)]],
     ports |-> ports, selected |-> selected, restarts |-> restarts, stopping |-> stopping,
     folder |-> Reference, refresh |-> Reference]

Init ==
    \E selected \in Ports :
        s = [selected |-> selected, original |-> selected, listed |-> Ports,
             restarts |-> {}, stopping |-> {}, focus |-> NoFocus, inputs |-> 0, draws |-> 0,
             view |-> Snapshot(Ports, selected, {}, {}), drewOriginalOn |-> FALSE,
             showedDisabledTarget |-> FALSE,
             last |-> [port |-> 0, control |-> "none", outcome |-> "none", sameOtherPort |-> TRUE, retainedSelection |-> TRUE]]

Draw ==
    /\ s.draws < 3
    /\ s' = [s EXCEPT !.view = Snapshot(s.listed, s.selected, s.restarts, s.stopping),
                       !.draws = @ + 1,
                       !.drewOriginalOn = @ \/ (s.listed = Ports /\ s.selected = s.original /\
                                                 s.restarts = {s.original}),
                       !.showedDisabledTarget = @ \/ s.stopping # {}]

Focus(port, control) ==
    /\ s.inputs < 5
    /\ port \in s.view.ports /\ s.view.rows[port][control].enabled
    /\ s.focus = NoFocus
    /\ s' = [s EXCEPT !.focus = [port |-> port, control |-> control]]

Activate ==
    /\ s.focus # NoFocus
    /\ LET port == s.focus.port
           control == s.focus.control
           enabled == port \notin s.stopping /\
                       (control # "select" \/ (port \in s.listed /\ port # s.selected))
           outcome == CASE port \in s.stopping -> "pendingStop"
                          [] ~enabled -> "unavailableSelection"
                          [] control = "restart" /\ port \notin s.listed -> "obsoleteRestart"
                          [] OTHER -> "applied"
           selected == IF enabled /\ control = "select" THEN port ELSE s.selected
           restarts == CASE ~enabled \/ control = "select" -> s.restarts
                          [] control = "stop" \/ port \in s.restarts -> s.restarts \ {port}
                          [] OTHER -> s.restarts \cup {port}
       IN s' = [s EXCEPT !.focus = NoFocus, !.inputs = @ + 1, !.selected = selected, !.restarts = restarts,
                         !.stopping = IF enabled /\ control = "stop" THEN @ \cup {port} ELSE @,
                         !.last = [port |-> port, control |-> control, outcome |-> outcome,
                                   sameOtherPort |-> s.restarts \cap Other(port) = restarts \cap Other(port),
                                   retainedSelection |-> selected = s.selected]]

FinishStop(port) ==
    /\ port \in s.stopping
    /\ s' = [s EXCEPT !.listed = @ \ {port}, !.stopping = @ \ {port}]

Next == Draw \/ (\E p \in Ports : FinishStop(p) \/ (\E c \in Controls : Focus(p, c))) \/ Activate
Spec == Init /\ [][Next]_s

PerPortGlyphsShareSizeAndHitTarget ==
    /\ s.view.folder = Reference /\ s.view.refresh = Reference
    /\ \A p \in s.view.ports, c \in Controls :
         LET row == s.view.rows[p][c]
         IN /\ row.points = RowGlyphPoints /\ 0 < row.points
            /\ row.points <= row.height /\ row.height <= RowHeight
            /\ row.width = s.view.folder.width /\ row.height = s.view.refresh.height

RenderedStateIdentifiesItsPortAndAction ==
    \A p \in s.view.ports, c \in Controls :
        LET row == s.view.rows[p][c]
        IN /\ row.port = p /\ row.action = c
           /\ row.isCurrent = (c = "select" /\ p = s.view.selected)
           /\ row.isOn = (c = "restart" /\ p \in s.view.restarts)
           /\ row.enabled = (p \notin s.view.stopping)
           /\ row.symbol = Glyph(p, c, s.view.selected, s.view.restarts)

ActivationIsScopedToItsPort ==
    /\ s.last.sameOtherPort
    /\ s.last.control \in {"restart", "stop"} => s.last.retainedSelection

NoMixedStatesAcrossSwitch ==
    ~(s.drewOriginalOn /\ s.view.ports = Ports /\ s.view.selected # s.original /\
      s.view.restarts = {s.view.selected})

NoDisabledTargetAfterStop == ~s.showedDisabledTarget
NoFocusedActionRefusedDuringPendingStop == s.last.outcome # "pendingStop"
NoObsoleteRestartDelivery == s.last.outcome # "obsoleteRestart"
====
