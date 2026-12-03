---- MODULE MenuPagination ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Ports == <<"15001", "15002", "15003">>
Pages(count, cap) == IF count = 0 THEN 1 ELSE (count + cap - 1) \div cap
Views == {"compact", "large"}
Capacity(view) == IF view = "compact" THEN 1 ELSE 3
PageIndexes == {i \in 1..s.count : ((i - 1) \div Capacity(s.view)) = s.page}
Displayed == {Ports[i] : i \in PageIndexes}
Init == \E count \in 0..3, view \in Views :
    s = [count |-> count, view |-> view, page |-> 0, selected |-> "15001",
         visited |-> {}, adjustment |-> 0, usedPager |-> FALSE, clamped |-> FALSE]
MovePage(direction) ==
    /\ LET next == IF direction = "next" THEN s.page + 1 ELSE s.page - 1
       IN /\ next \in 0..(Pages(s.count, Capacity(s.view)) - 1)
          /\ s' = [s EXCEPT !.page = next, !.usedPager = TRUE]
Refresh(count, view) ==
    /\ s.adjustment < 1 /\ (count # s.count \/ view # s.view)
    /\ LET last == Pages(count, Capacity(view)) - 1
       IN s' = [s EXCEPT !.count = count, !.view = view, !.adjustment = @ + 1,
                         !.clamped = last < s.page, !.page = IF last < s.page THEN last ELSE @]
InspectRows ==
    /\ ~(Displayed \subseteq s.visited) /\ s' = [s EXCEPT !.visited = @ \cup Displayed]
Next == (\E d \in {"previous", "next"} : MovePage(d)) \/ (\E c \in 0..3, v \in Views : Refresh(c, v)) \/ InspectRows
Spec == Init /\ [][Next]_s
PageValidAndEveryPortHasAPage ==
    /\ s.page \in 0..(Pages(s.count, Capacity(s.view)) - 1)
    /\ \A index \in 1..s.count : ((index - 1) \div Capacity(s.view)) < Pages(s.count, Capacity(s.view))
    /\ Cardinality(Displayed) <= Capacity(s.view)
FinderStatusKeepsSavedPort == s.selected = "15001"
NoAllRowsReachedInCompactMenu ==
    ~(s.count = 3 /\ s.view = "compact" /\ s.usedPager /\ s.adjustment = 0 /\
      s.visited = {Ports[i] : i \in 1..3})
NoClampedPage == ~s.clamped
====
