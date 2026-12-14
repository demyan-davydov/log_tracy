//! The index of the main view: the records the filters let through, as their indexes
//! in the offset index.
module domain.index.filter_index;

import utils.sorted_numbers : SortedNumbers;

//! filter index refers to file index: a bitmap or a sorted array per 65 536 records
alias FilterIndex = SortedNumbers;
