module urt_config;

import urt.mem.page : PageClass;

version (EbyteNB183) enum small_capacity = 368;
else enum small_capacity = 352;

// smallest first
static immutable PageClass[2] page_classes = [PageClass(small_capacity, 8, 4), PageClass(1632, 4, 2)];
