------------------------------ MODULE Listing ------------------------------
\* RedisChannelState: the last connection of a channel has left, and its server
\* takes the channel off the list (_unlist) while another server joins it
\* (_listed). That one may die at any point. Channels that are not listed are
\* not looked at by those who search for the dead.
CONSTANT Together \* one server: one script sees both keys, and the list comes
                  \* after the entry, in the script that writes it or in the
                  \* command behind it
VARIABLES listed, row, join, off
vars == <<listed,row,join,off>>
Init == listed = TRUE /\ row = FALSE /\ join = {"row","list"} /\ off = "exists"
Row ==
  /\ "row" \in join /\ row' = TRUE
  /\ join' = (join \ {"row"}) \cup (IF Together THEN {} ELSE {"again"})
  /\ UNCHANGED <<listed,off>>
List ==
  /\ "list" \in join
  /\ Together => "row" \notin join \* order guard
  /\ listed' = TRUE
  /\ join' = join \ {"list"} /\ UNCHANGED <<row,off>>
\* Once both are answered; it dies only before it sent this one, so what was
\* sent arrives.
Again ==
  /\ join = {"again"} /\ listed' = TRUE /\ join' = {} /\ UNCHANGED <<row,off>>
Exists ==
  /\ off = "exists"
  /\ IF Together
     THEN /\ listed' = (listed /\ row) /\ off' = "done"
     ELSE /\ off' = (IF row THEN "done" ELSE "remove") /\ UNCHANGED listed
  /\ UNCHANGED <<row,join>>
Remove ==
  /\ off = "remove" /\ listed' = FALSE /\ off' = "look"
  /\ UNCHANGED <<row,join>>
Look ==
  /\ off = "look"
  /\ LET there == row \* look guard
     IN listed' = (listed \/ there)
  /\ off' = "done" /\ UNCHANGED <<row,join>>
Next == Row \/ List \/ Again \/ Exists \/ Remove \/ Look
Spec == Init /\ [][Next]_vars
\* As soon as both are through, a channel with a connection is on the list.
Listed == off = "done" /\ join \subseteq {"again"} /\ row => listed
Joined == off = "done" /\ join = {} /\ row => listed
=============================================================================
