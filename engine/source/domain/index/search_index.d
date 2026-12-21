//! The index of the search view: the records the search found, as their indexes in the
//! offset index.
module domain.index.search_index;

import utils.sorted_numbers : SortedNumbers;

//! search index refers to file index: a bitmap or a sorted array per 65 536 records
alias SearchIndex = SortedNumbers;
