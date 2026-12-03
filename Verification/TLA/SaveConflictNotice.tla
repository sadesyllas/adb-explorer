---- MODULE SaveConflictNotice ----
EXTENDS Naturals, FiniteSets, Sequences

CONSTANT NoOfResults, HistoryLimit
VARIABLE s
Items == {"document", "second", "third"}
Versions == {"base1", "base2"}
Entry(item, base) == [item |-> item, base |-> base]
WithoutItem(history, item) == SelectSeq(history, LAMBDA entry : entry.item # item)
InHistory(entry) == \E i \in 1..Len(s.history) : s.history[i] = entry
NoResult == [item |-> "none", base |-> "none", conflict |-> FALSE, repeated |-> FALSE,
             notice |-> FALSE, number |-> 0, versionChanged |-> FALSE]

Init ==
    s = [history |-> <<>>, results |-> <<>>, notices |-> {}, delivered |-> {}, last |-> NoResult,
         evicted |-> {}, emittedAgainAfterEviction |-> FALSE]

Conflict(item, base) ==
    /\ Len(s.results) < NoOfResults
    /\ LET key == Entry(item, base)
           repeated == InHistory(key)
           recent == WithoutItem(s.history, item)
           atLimit == Len(recent) = HistoryLimit
           trimmed == IF atLimit THEN Tail(recent) ELSE recent
           number == Len(s.results) + 1
           differentBase == \E i \in 1..Len(s.history) :
               s.history[i].item = item /\ s.history[i].base # base
           outcome == [item |-> item, base |-> base, conflict |-> TRUE, repeated |-> repeated,
                       notice |-> ~repeated, number |-> number, versionChanged |-> differentBase]
       IN s' = [s EXCEPT !.results = Append(@, outcome), !.last = outcome,
                         !.history = IF repeated THEN @ ELSE Append(trimmed, key),
                         !.notices = IF repeated THEN @ ELSE @ \cup {number},
                         !.evicted = IF ~repeated /\ atLimit THEN @ \cup {Head(recent)} ELSE @,
                         !.emittedAgainAfterEviction = @ \/ (~repeated /\ key \in s.evicted)]

SuccessfulSave(item, base) ==
    /\ Len(s.results) < NoOfResults
    /\ LET outcome == [NoResult EXCEPT !.item = item, !.base = base, !.number = Len(s.results) + 1]
       IN s' = [s EXCEPT !.results = Append(@, outcome), !.last = outcome,
                         !.history = WithoutItem(s.history, item)]

Present(number) ==
    /\ number \in s.notices \ s.delivered
    /\ s' = [s EXCEPT !.delivered = @ \cup {number}]

Next == (\E item \in Items, base \in Versions : Conflict(item, base) \/ SuccessfulSave(item, base)) \/
        (\E number \in 1..NoOfResults : Present(number))
Spec == Init /\ [][Next]_s

AtMostOneRememberedBasePerItem ==
    /\ Len(s.history) <= HistoryLimit
    /\ \A i, j \in 1..Len(s.history) : i # j => s.history[i].item # s.history[j].item
NoticeCountMatchesNewConflicts ==
    /\ s.notices = {i \in 1..Len(s.results) : s.results[i].conflict /\ ~s.results[i].repeated}
    /\ s.delivered \subseteq s.notices
ConflictsRemainReportedWhenNoticeIsSuppressed ==
    \A i \in 1..Len(s.results) :
        s.results[i].repeated => s.results[i].conflict /\ i \notin s.notices

NoSameBaseNoticeSuppressed ==
    ~(s.last.repeated /\ s.last.conflict /\ Cardinality(s.notices) = 1 /\ Cardinality(s.delivered) = 1)
NoNewBaseNoticeForSameItem ==
    ~(s.last.versionChanged /\ s.last.conflict /\ s.last.number \in s.delivered /\ Cardinality(s.notices) = 2)
NoEvictedConflictCanNotifyAgain == ~s.emittedAgainAfterEviction
====
