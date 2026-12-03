---- MODULE ServerDiscovery ----
EXTENDS Naturals, FiniteSets

CONSTANT Control
VARIABLE s
Ports == {"origin", "forward", "sdk", "unrelated"}
Owners == {"opaque", "daemon", "service"}
Owner(port) ==
    CASE port \in {"origin", "forward"} -> "opaque"
      [] port = "sdk" -> "daemon"
      [] OTHER -> "service"
Known == {"origin", "forward", "unrelated"}
Candidates == {p \in s.observed : p \in Known \/ Owner(p) = "daemon"}
Query == {p \in s.observed : Owner(p) # "daemon" \/ (p = "sdk" /\ p \in Candidates)}

NoEvidence == [speaks |-> FALSE, table |-> FALSE, uncertain |-> FALSE, forwards |-> {}]

Replies(port) ==
    CASE port = "origin" -> {"originTable", "unavailableTable", "invalidVersion"}
      [] port \in {"forward", "sdk"} -> {"emptyTable", "unavailableTable"}
      [] OTHER -> {"invalidVersion"}

Merge(port, reply) ==
    LET parsedVersion == reply # "invalidVersion"
        parsedTable == reply \in {"originTable", "emptyTable"}
        prior == IF Control = "forgetFailedProbes" /\ ~parsedTable THEN NoEvidence ELSE s.evidence[port]
        forwards == IF reply = "originTable" THEN {"forward"} ELSE {}
    IN [speaks |-> parsedVersion \/ prior.speaks, table |-> parsedTable, uncertain |-> ~parsedTable /\ parsedVersion,
        forwards |-> IF parsedTable THEN forwards ELSE prior.forwards]

Init ==
    s = [alive |-> Ports, observed |-> {}, queried |-> {}, reports |-> [p \in Ports |-> "none"],
         evidence |-> [p \in Ports |-> NoEvidence], phase |-> "idle", verified |-> {},
         rounds |-> 0, exits |-> 0, sawOriginTable |-> FALSE, failedPreviouslyKnownTable |-> FALSE]

Inventory ==
    /\ s.phase = "idle" /\ s.rounds < 2
    /\ s' = [s EXCEPT !.phase = "probing", !.observed = s.alive, !.queried = {},
                       !.reports = [p \in Ports |-> "none"], !.rounds = @ + 1]

Exit(port) ==
    /\ port \in s.alive /\ s.exits = 0
    /\ LET departed == IF port = "origin" THEN {"origin", "forward"} ELSE {port}
       IN s' = [s EXCEPT !.alive = @ \ departed, !.exits = @ + 1,
                         !.evidence = [p \in Ports |-> IF p \in departed THEN NoEvidence ELSE s.evidence[p]]]

Probe(port, reply) ==
    /\ s.phase = "probing" /\ port \in Query \cap s.alive /\ port \notin s.queried
    /\ port = "origin" /\ reply = "invalidVersion" => s.sawOriginTable
    /\ s' = [s EXCEPT !.reports[port] = reply, !.queried = @ \cup {port},
                       !.evidence[port] = Merge(port, reply)]

Admissible(owner) ==
    LET members == {p \in s.observed : Owner(p) = owner}
        current == members \cap s.queried \cap s.alive
        hasMissingProof == \E p \in current :
            ~s.evidence[p].table /\ (s.evidence[p].speaks \/ s.evidence[p].uncertain)
        excluded == UNION {s.evidence[p].forwards : p \in current}
        reporting == {p \in current \cap Candidates : s.evidence[p].table}
    IN IF current # members THEN {}
       ELSE IF owner = "daemon" THEN reporting
       ELSE IF hasMissingProof THEN {}
       ELSE reporting \ excluded

Publish ==
    /\ s.phase = "probing" /\ Query \cap s.alive \subseteq s.queried
    /\ s' = [s EXCEPT !.phase = "idle", !.verified = UNION {Admissible(owner) : owner \in Owners},
                       !.sawOriginTable = @ \/ s.reports["origin"] = "originTable",
                       !.failedPreviouslyKnownTable = s.sawOriginTable /\
                           s.reports["origin"] \in {"unavailableTable", "invalidVersion"}]

Next == Inventory \/ (\E p \in Ports : Exit(p) \/ (\E reply \in Replies(p) : Probe(p, reply))) \/ Publish
Spec == Init /\ [][Next]_s

ForwardAndUnrelatedNeverVerified == s.verified \cap {"forward", "unrelated"} = {}
OnlyObservedListenersCanBeProbed == s.queried \subseteq Query
ForwardEvidenceSurvivesFailedTable ==
    s.phase = "idle" /\ s.failedPreviouslyKnownTable /\ "origin" \in s.alive =>
        "forward" \in s.evidence["origin"].forwards /\ ~s.evidence["origin"].table

NoUnknownPortDiscovered == "sdk" \notin s.verified
NoRepeatedFailedProbe ==
    ~(s.phase = "idle" /\ s.rounds = 2 /\ s.failedPreviouslyKnownTable /\
      s.reports["origin"] = "unavailableTable" /\ s.reports["forward"] = "emptyTable" /\
      "forward" \in s.evidence["origin"].forwards /\ s.verified \cap {"origin", "forward"} = {})
NoMalformedFollowupProtected ==
    ~(s.phase = "idle" /\ s.failedPreviouslyKnownTable /\ s.reports["origin"] = "invalidVersion" /\
      s.reports["forward"] = "emptyTable" /\ "forward" \in s.evidence["origin"].forwards /\
      s.verified \cap {"origin", "forward"} = {})
NoInitialManualServerVerified == ~("origin" \in s.verified /\ "forward" \notin s.verified)
====
