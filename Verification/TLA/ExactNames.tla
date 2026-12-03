---- MODULE ExactNames ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Names == {"caseA", "caseB", "unicodeA", "unicodeB", "invalid"}
Plain(name) == CASE name \in {"caseA", "caseB"} -> "case"
                 [] name \in {"unicodeA", "unicodeB"} -> "unicode"
                 [] OTHER -> "safeName"
Label(name, names) ==
    IF name = "caseB" /\ "caseA" \in names THEN "caseSuffix"
    ELSE IF name = "unicodeB" /\ "unicodeA" \in names THEN "unicodeSuffix"
    ELSE Plain(name)
Init == s = [names |-> {}, labels |-> [n \in {} |-> ""], original |-> "none",
             lookup |-> "none", revisions |-> 0, retained |-> FALSE]
Refresh(names) ==
    /\ s.revisions < 2
    /\ s' = [s EXCEPT !.names = names, !.labels = [n \in names |-> Label(n, names)], !.revisions = @ + 1]
BeginLookup(name) ==
    /\ name \in s.names /\ s.original = "none"
    /\ s' = [s EXCEPT !.original = name]
Reopen ==
    /\ ~s.retained /\ s' = [s EXCEPT !.retained = TRUE]
Resolve ==
    /\ s.original # "none" /\ s.lookup = "none"
    /\ s' = [s EXCEPT !.lookup = IF s.original \in s.names THEN s.original ELSE "missing"]
Next == (\E n \in SUBSET Names : Refresh(n)) \/ (\E n \in Names : BeginLookup(n)) \/ Reopen \/ Resolve
Spec == Init /\ [][Next]_s
NamesStayDistinct == Cardinality({s.labels[n] : n \in s.names}) = Cardinality(s.names)
LookupUsesExactBytes == s.lookup \in Names => s.lookup = s.original
NoCollisionLabel == ~("caseB" \in s.names /\ s.labels["caseB"] = "caseSuffix")
NoResolvedUnrepresentableName == ~(s.retained /\ s.lookup = "invalid")
NoRetiredNameRefusal == s.lookup # "missing"
====
