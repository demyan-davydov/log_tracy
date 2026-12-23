//! The index of the search view: the records the search found, as their ranks (their places in the order the
//! views show: their numbers in the order of the file, ViewIndexes).
module domain.index.search_index;

import utils.sorted_numbers : SortedNumbers;

//! the ranks of the records of the search view: a bitmap or a sorted array per 65 536 ranks
alias SearchIndex = SortedNumbers;
