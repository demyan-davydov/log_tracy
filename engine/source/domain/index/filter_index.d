//! The index of the main view: the records the filters let through, as their ranks (their places in the order
//! the views show: their numbers in the order of the file, ViewIndexes).
module domain.index.filter_index;

import utils.sorted_numbers : SortedNumbers;

//! the ranks of the records of the main view: a bitmap or a sorted array per 65 536 ranks
alias FilterIndex = SortedNumbers;
