/// Responsive breakpoint separating narrow single-pane (< 600dp)
/// from wide dual-pane (>= 600dp) layouts (Rule 5).
const double kiteonWideBreakpoint = 600.0;

bool isWideLayout(double width) => width >= kiteonWideBreakpoint;
