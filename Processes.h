#import <UIKit/UIKit.h>

/// Per-process monitor: adaptive table (fixed name column + horizontally
/// scrolling metric columns) with an expandable detail card per process.
@interface ProcessesController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property(nonatomic, copy) dispatch_block_t openSettings;
@end
