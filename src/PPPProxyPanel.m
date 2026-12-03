#import "PPPProxyPanel.h"
#import "PPPSettings.h"
#import "PPPRuntimeConfig.h"
#import "PPPSocketHook.h"
#import "PPPAVRelay.h"
#import "PPPLog.h"
#import "PPPVersion.h"

#import <UIKit/UIKit.h>

typedef NS_ENUM(NSInteger, PPPSection) {
    PPPSectionMaster      = 0,
    PPPSectionType        = 1,
    PPPSectionConnection  = 2,
    PPPSectionAuth        = 3,
    PPPSectionStored      = 4,
    PPPSectionAdvanced    = 5,
    PPPSectionDiagnostics = 6,
    PPPSectionCount       = 7,
};

static UIWindow *g_panelWindow = nil;
static __weak UIWindow *g_previousKeyWindow = nil;

#pragma mark - Small UI helpers

static UIButton *PPPBarButton(NSString *symbolName, UIColor *tint) {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.frame = CGRectMake(0, 0, 34, 34);
    button.backgroundColor = [UIColor whiteColor];
    button.layer.cornerRadius = 17.0;
    button.layer.masksToBounds = YES;
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithWeight:UIImageSymbolWeightSemibold];
    [button setImage:[UIImage systemImageNamed:symbolName withConfiguration:config]
            forState:UIControlStateNormal];
    button.tintColor = tint;
    return button;
}

static void PPPSafePresentActionSheet(UIViewController *presenter,
                                      UIAlertController *sheet,
                                      UIView *sourceView,
                                      UIBarButtonItem *barButton) {
    UIPopoverPresentationController *popover = sheet.popoverPresentationController;
    if (popover) {
        if (barButton) {
            popover.barButtonItem = barButton;
        } else {
            UIView *source = (sourceView && sourceView.window) ? sourceView : presenter.view;
            popover.sourceView = source;
            popover.sourceRect = (source == sourceView)
                ? sourceView.bounds
                : CGRectMake(source.bounds.size.width / 2.0,
                             source.bounds.size.height / 2.0, 1, 1);
        }
    }
    [presenter presentViewController:sheet animated:YES completion:nil];
}

#pragma mark - Log viewer

@interface PPPLogViewController : UIViewController
@property (nonatomic, strong) UITextView *textView;
@end

@implementation PPPLogViewController

- (void)loadView {
    UIView *root = [[UIView alloc] initWithFrame:[UIScreen mainScreen].bounds];
    root.backgroundColor = [UIColor systemBackgroundColor];
    UITextView *textView = [[UITextView alloc] init];
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    textView.editable = NO;
    textView.selectable = YES;
    textView.alwaysBounceVertical = YES;
    textView.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightRegular];
    textView.backgroundColor = [UIColor systemBackgroundColor];
    textView.textColor = [UIColor labelColor];
    [root addSubview:textView];
    [NSLayoutConstraint activateConstraints:@[
        [textView.leadingAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.leadingAnchor],
        [textView.trailingAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.trailingAnchor],
        [textView.topAnchor constraintEqualToAnchor:root.safeAreaLayoutGuide.topAnchor],
        [textView.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
    ]];
    self.view = root;
    self.textView = textView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"运行日志";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"操作"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(showActions)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadLog];
}

- (void)reloadLog {
    NSString *text = [NSString stringWithFormat:@"%@\n\n──── 日志 ────\n%@",
                      PPPLogDiagnosticsReport(), PPPLogAllLines()];
    self.textView.text = text;
    if (text.length) {
        [self.textView scrollRangeToVisible:NSMakeRange(text.length - 1, 1)];
    }
}

- (void)showActions {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"日志操作"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"刷新" style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *a) { [weakSelf reloadLog]; }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"复制全部日志" style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *a) {
        [UIPasteboard generalPasteboard].string = PPPLogAllLines();
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"复制诊断摘要" style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *a) {
        [UIPasteboard generalPasteboard].string = PPPLogDiagnosticsReport();
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"清空日志" style:UIAlertActionStyleDestructive
                                             handler:^(UIAlertAction *a) {
        PPPLogClear();
        [weakSelf reloadLog];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"重置连接统计" style:UIAlertActionStyleDestructive
                                             handler:^(UIAlertAction *a) {
        PPPLogResetStats();
        [weakSelf reloadLog];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    PPPSafePresentActionSheet(self, sheet, nil, self.navigationItem.rightBarButtonItem);
}

@end

#pragma mark - Panel view controller

@interface PPPProxyPanelViewController : UIViewController
    <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate>

@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UITextField *serverField;
@property (nonatomic, strong) UITextField *portField;
@property (nonatomic, strong) UITextField *userField;
@property (nonatomic, strong) UITextField *passField;
@property (nonatomic, strong) UITextField *probeField;
@property (nonatomic, strong) UITextField *blockedHostsField;
@property (nonatomic, strong) UISwitch *masterSwitch;
@property (nonatomic, strong) UISwitch *blockSwitch;
@property (nonatomic, strong) UISwitch *socketSwitch;
@property (nonatomic, strong) UISwitch *quicSwitch;
@property (nonatomic, strong) UISwitch *videoRelaySwitch;
@property (nonatomic, strong) UISwitch *tuningSwitch;
@property (nonatomic, strong) UISwitch *verboseSwitch;
@property (nonatomic, strong) UISwitch *observationSwitch;
@property (nonatomic, strong) UIButton *saveButton;
@property (nonatomic, strong) NSMutableArray<NSString *> *statusLines;
@property (nonatomic, assign) NSUInteger pingGeneration;
@property (nonatomic, assign) double lastProbeTime;

@end

@implementation PPPProxyPanelViewController

- (void)loadView {
    UITableView *tableView = [[UITableView alloc] initWithFrame:[UIScreen mainScreen].bounds
                                                          style:UITableViewStyleInsetGrouped];
    tableView.dataSource = self;
    tableView.delegate = self;
    tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    tableView.rowHeight = 48.0;
    self.view = tableView;
    self.tableView = tableView;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"代理";

    UIButton *close = PPPBarButton(@"xmark", [UIColor darkGrayColor]);
    [close addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:close];

    UIButton *save = PPPBarButton(@"checkmark", [UIColor systemBlueColor]);
    [save addTarget:self action:@selector(saveTapped) forControlEvents:UIControlEventTouchUpInside];
    self.saveButton = save;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:save];

    self.statusLines = [NSMutableArray array];
    [self.tableView reloadData];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self updateSaveButton];
    [self refreshStatuses];
}

#pragma mark - Data sync

/** Keep edits in the model so a table reload (type switch, ping result) does not
 *  discard text the user has already typed. Persisted only on "Save". */
- (void)syncFieldsToProfile {
    PPPProxyProfile *p = [PPPSettings shared].activeProfile;
    if (!p) return;
    p.host = self.serverField.text ?: @"";
    p.port = [self.portField.text integerValue];
    p.username = self.userField.text ?: @"";
    p.password = self.passField.text ?: @"";
    // The diagnostics cell may not exist yet on the very first layout pass.
    if (self.probeField) [PPPSettings shared].probeHost = self.probeField.text ?: @"";
    if (self.blockedHostsField) [PPPSettings shared].blockedHosts = self.blockedHostsField.text ?: @"";
}

- (void)updateSaveButton {
    NSString *host = [self.serverField.text stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSInteger port = [self.portField.text integerValue];
    BOOL valid = host.length > 0 && port > 0 && port <= 65535;
    self.saveButton.enabled = valid;
    self.saveButton.tintColor = valid ? [UIColor systemBlueColor] : [UIColor systemGray3Color];
    self.saveButton.backgroundColor = valid ? [UIColor whiteColor] : [UIColor systemGray5Color];
}

- (void)refreshStatuses {
    PPPSettings *settings = [PPPSettings shared];

    // Throttle: opening/closing the panel repeatedly used to stack full proxy
    // handshakes on background queues. Keep the previous results for 10s and
    // let any in-flight completions still land (generation is NOT bumped).
    double now = PPPMonotonicSeconds();
    if (self.statusLines.count > 0 && (now - self.lastProbeTime) < 10.0) return;
    self.lastProbeTime = now;
    NSUInteger generation = ++self.pingGeneration;
    NSInteger count = (NSInteger)settings.profiles.count;

    self.statusLines = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
    for (PPPProxyProfile *p in settings.profiles) {
        [self.statusLines addObject:[p isValid]
            ? [NSString stringWithFormat:@"%@, 正在检查...", p.typeName]
            : @"未配置"];
    }
    [self.tableView reloadData];

    NSString *probeHost = [settings.probeHost copy] ?: @"www.google.com";
    for (NSInteger index = 0; index < count; index++) {
        PPPProxyProfile *profile = settings.profiles[index];
        if (![profile isValid]) continue;
        __weak typeof(self) weakSelf = self;
        PPPMeasureProxyLatency(profile, probeHost, ^(NSInteger milliseconds, BOOL reachable, NSString *detail) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || generation != self.pingGeneration) return;
            if (index >= (NSInteger)self.statusLines.count) return;
            self.statusLines[index] = reachable
                ? [NSString stringWithFormat:@"已连接, Ping: %ld 毫秒", (long)milliseconds]
                : [NSString stringWithFormat:@"无法连接 · %@", detail ?: @"未知错误"];
            NSIndexPath *path = [NSIndexPath indexPathForRow:index + 1
                                                  inSection:PPPSectionStored];
            [self.tableView reloadRowsAtIndexPaths:@[path]
                                  withRowAnimation:UITableViewRowAnimationNone];
        });
    }
}

#pragma mark - Cell construction

/** Add a borderless input row like Telegram's underlined fields. */
- (void)addTextFieldToCell:(UITableViewCell *)cell
               placeholder:(NSString *)placeholder
                      text:(NSString *)text
              keyboardType:(UIKeyboardType)keyboardType
                    secure:(BOOL)secure
                    assign:(void (^)(UITextField *field))assign {
    UITextField *field = [[UITextField alloc] init];
    field.translatesAutoresizingMaskIntoConstraints = NO;
    field.placeholder = placeholder;
    field.text = text;
    field.font = [UIFont systemFontOfSize:17.0];
    field.keyboardType = keyboardType;
    field.secureTextEntry = secure;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.clearButtonMode = UITextFieldViewModeWhileEditing;
    field.returnKeyType = UIReturnKeyDone;
    field.delegate = self;
    [field addTarget:self action:@selector(textDidChange:)
        forControlEvents:UIControlEventEditingChanged];
    [cell.contentView addSubview:field];
    [NSLayoutConstraint activateConstraints:@[
        [field.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:20.0],
        [field.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-20.0],
        [field.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:4.0],
        [field.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-4.0],
    ]];
    if (assign) assign(field);
}

- (UISwitch *)switchInCell:(UITableViewCell *)cell
                       on:(BOOL)on
                   action:(SEL)action {
    UISwitch *control = [[UISwitch alloc] init];
    control.on = on;
    [control addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = control;
    return control;
}

- (void)configureStoredCell:(UITableViewCell *)cell
                    profile:(PPPProxyProfile *)profile
                      index:(NSInteger)index {
    PPPSettings *settings = [PPPSettings shared];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    UILabel *tick = [[UILabel alloc] init];
    tick.translatesAutoresizingMaskIntoConstraints = NO;
    tick.text = (index == settings.activeIndex) ? @"✓" : @"";
    tick.textColor = [UIColor systemBlueColor];
    tick.font = [UIFont boldSystemFontOfSize:16.0];
    [cell.contentView addSubview:tick];

    UILabel *title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = [profile displayAddress];
    title.font = [UIFont systemFontOfSize:16.0];
    [cell.contentView addSubview:title];

    UILabel *subtitle = [[UILabel alloc] init];
    subtitle.translatesAutoresizingMaskIntoConstraints = NO;
    NSString *status = index < (NSInteger)self.statusLines.count ? self.statusLines[index] : @"";
    subtitle.text = status;
    subtitle.font = [UIFont systemFontOfSize:12.0];
    subtitle.textColor = [status hasPrefix:@"已连接"] ? [UIColor systemBlueColor]
                                                      : [UIColor secondaryLabelColor];
    subtitle.numberOfLines = 2;
    [cell.contentView addSubview:subtitle];

    [NSLayoutConstraint activateConstraints:@[
        [tick.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16.0],
        [tick.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor],
        [tick.widthAnchor constraintEqualToConstant:20.0],
        [title.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:38.0],
        [title.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-46.0],
        [title.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:7.0],
        [subtitle.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [subtitle.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:1.0],
    ]];

    UIButton *info = [UIButton buttonWithType:UIButtonTypeInfoLight];
    info.tintColor = [UIColor systemBlueColor];
    info.tag = index;
    [info addTarget:self action:@selector(infoTapped:) forControlEvents:UIControlEventTouchUpInside];
    cell.accessoryView = info;
}

- (void)configureCell:(UITableViewCell *)cell atIndexPath:(NSIndexPath *)indexPath {
    PPPSettings *settings = [PPPSettings shared];
    PPPProxyProfile *active = settings.activeProfile;
    __weak typeof(self) weakSelf = self;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.tintColor = [UIColor systemBlueColor];

    switch ((PPPSection)indexPath.section) {
        case PPPSectionMaster: {
            cell.textLabel.text = @"使用代理";
            self.masterSwitch = [self switchInCell:cell on:settings.enabled
                                            action:@selector(masterChanged:)];
            break;
        }
        case PPPSectionType: {
            NSArray *names = @[@"SOCKS5", @"HTTP", @"HTTPS"];
            cell.textLabel.text = names[indexPath.row];
            cell.accessoryType = (active.type == (PPPProxyType)indexPath.row)
                ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            break;
        }
        case PPPSectionConnection: {
            if (indexPath.row == 0) {
                [self addTextFieldToCell:cell placeholder:@"服务器" text:active.host
                            keyboardType:UIKeyboardTypeURL secure:NO
                                  assign:^(UITextField *f) { weakSelf.serverField = f; }];
            } else if (indexPath.row == 1) {
                NSString *portText = active.port > 0
                    ? [NSString stringWithFormat:@"%ld", (long)active.port] : @"";
                [self addTextFieldToCell:cell placeholder:@"端口" text:portText
                            keyboardType:UIKeyboardTypeNumberPad secure:NO
                                  assign:^(UITextField *f) { weakSelf.portField = f; }];
            } else {
                [self addTextFieldToCell:cell placeholder:@"Ping 对照域名（留空=自动选最慢域名）"
                                    text:settings.probeHost
                            keyboardType:UIKeyboardTypeURL secure:NO
                                  assign:^(UITextField *f) { weakSelf.probeField = f; }];
            }
            break;
        }
        case PPPSectionAuth: {
            if (indexPath.row == 0) {
                [self addTextFieldToCell:cell placeholder:@"用户名" text:active.username
                            keyboardType:UIKeyboardTypeDefault secure:NO
                                  assign:^(UITextField *f) { weakSelf.userField = f; }];
            } else {
                [self addTextFieldToCell:cell placeholder:@"密码" text:active.password
                            keyboardType:UIKeyboardTypeDefault secure:YES
                                  assign:^(UITextField *f) { weakSelf.passField = f; }];
            }
            break;
        }
        case PPPSectionStored: {
            NSInteger count = (NSInteger)settings.profiles.count;
            NSInteger addRow = 0;
            NSInteger shareRow = count + 1;
            if (indexPath.row == addRow) {
                cell.textLabel.text = @"添加代理";
                cell.textLabel.textColor = [UIColor systemBlueColor];
                cell.imageView.image = [UIImage systemImageNamed:@"plus"];
                cell.imageView.tintColor = [UIColor systemBlueColor];
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else if (indexPath.row == shareRow) {
                cell.textLabel.text = @"分享代理列表";
                cell.textLabel.textColor = [UIColor systemBlueColor];
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else {
                NSInteger index = indexPath.row - 1;
                if (index >= 0 && index < count) {
                    [self configureStoredCell:cell profile:settings.profiles[index] index:index];
                }
            }
            break;
        }
        case PPPSectionAdvanced: {
            if (indexPath.row == 0) {
                cell.textLabel.text = @"低级 Socket 重定向";
                cell.detailTextLabel.text = @"SOCKS5 建议开启 · 接管 Cronet / 视频流";
                self.socketSwitch = [self switchInCell:cell on:settings.socketHookEnabled
                                                action:@selector(socketChanged:)];
            } else if (indexPath.row == 1) {
                cell.textLabel.text = @"阻断 QUIC (UDP/443)";
                cell.detailTextLabel.text = @"独立于低级重定向生效";
                self.quicSwitch = [self switchInCell:cell on:settings.blockQUIC
                                              action:@selector(quicChanged:)];
            } else if (indexPath.row == 2) {
                cell.textLabel.text = @"视频代理转发（实验）";
                cell.detailTextLabel.text = @"AVPlayer/AVURLAsset 改走 NSURLSession · 默认关";
                self.videoRelaySwitch = [self switchInCell:cell on:settings.videoRelayEnabled
                                                    action:@selector(videoRelayChanged:)];
            } else if (indexPath.row == 3) {
                cell.textLabel.text = @"卡顿缓解（连接池调优）";
                cell.detailTextLabel.text = @"并发 12 · 管线化 · 超时 20s · 对 X 通常无效";
                self.tuningSwitch = [self switchInCell:cell on:settings.connectionTuningEnabled
                                                action:@selector(tuningChanged:)];
            } else if (indexPath.row == 4) {
                cell.textLabel.text = @"域名短路（推荐）";
                cell.detailTextLabel.text = @"把 grok/遥测/广告请求在 App 内直接取消 · 即时生效";
                self.blockSwitch = [self switchInCell:cell on:settings.requestBlockEnabled
                                               action:@selector(blockChanged:)];
            } else {
                [self addTextFieldToCell:cell
                             placeholder:@"拦截域名，逗号分隔（留空用默认）"
                                    text:settings.blockedHosts
                            keyboardType:UIKeyboardTypeURL secure:NO
                                  assign:^(UITextField *f) { weakSelf.blockedHostsField = f; }];
            }
            break;
        }
        case PPPSectionDiagnostics: {
            if (indexPath.row == 0) {
                cell.textLabel.text = @"详细日志";
                cell.detailTextLabel.text = @"Trace / Debug 级别逐条输出";
                self.verboseSwitch = [self switchInCell:cell on:settings.verboseLogging
                                                 action:@selector(verboseChanged:)];
            } else if (indexPath.row == 1) {
                cell.textLabel.text = @"深度连接观测";
                cell.detailTextLabel.text = @"请求最终结果 / 连接 / DNS · 排查完可关闭";
                self.observationSwitch = [self switchInCell:cell on:settings.observationEnabled
                                                     action:@selector(observationChanged:)];
            } else if (indexPath.row == 2) {
                cell.textLabel.text = @"连接统计";
                cell.detailTextLabel.text = PPPLogDiagnosticsSummary();
                cell.detailTextLabel.numberOfLines = 4;
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else {
                cell.textLabel.text = @"查看运行日志";
                cell.textLabel.textColor = [UIColor systemBlueColor];
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            }
            break;
        }
        case PPPSectionCount:
            break;
    }
}

#pragma mark - UITableViewDataSource / Delegate

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return PPPSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch ((PPPSection)section) {
        case PPPSectionMaster:      return 1;
        case PPPSectionType:        return 3;
        case PPPSectionConnection:  return 3;
        case PPPSectionAuth:        return 2;
        case PPPSectionStored:      return (NSInteger)[PPPSettings shared].profiles.count + 2;
        case PPPSectionAdvanced:    return 6;
        case PPPSectionDiagnostics: return 4;
        case PPPSectionCount:       return 0;
    }
    return 0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    // The table is tiny (< 20 rows); fresh cells avoid any reuse-state bugs.
    // Advanced row 5 is a full-width text field, so it must use the plain
    // style — a Subtitle cell would stack its labels behind the field.
    BOOL textFieldRow = (indexPath.section == PPPSectionAdvanced && indexPath.row == 5);
    BOOL needsSubtitle = !textFieldRow &&
                         (indexPath.section == PPPSectionAdvanced ||
                          indexPath.section == PPPSectionDiagnostics);
    UITableViewCell *cell = [[UITableViewCell alloc]
                             initWithStyle:needsSubtitle ? UITableViewCellStyleSubtitle
                                                         : UITableViewCellStyleDefault
                             reuseIdentifier:[NSUUID UUID].UUIDString];
    [self configureCell:cell atIndexPath:indexPath];
    return cell;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch ((PPPSection)section) {
        case PPPSectionType:        return @"代理类型";
        case PPPSectionConnection:  return @"连接信息";
        case PPPSectionAuth:        return @"认证信息（可选）";
        case PPPSectionStored:      return @"已存代理";
        case PPPSectionAdvanced:    return @"高级";
        case PPPSectionDiagnostics: return @"诊断";
        default:                    return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch ((PPPSection)section) {
        case PPPSectionMaster:
            return @"代理设置仅对当前应用生效，双指长按可随时重新打开此面板。";
        case PPPSectionConnection:
            return @"Ping 只测「到代理的 CONNECT 隧道握手」，不等于请求往返耗时，两者都快也不能证明不卡。\n对照域名留空即自动选本次「按域名排行」里最慢 / 失败最多的域名；也可手动填（如 grok.com）。别填本来就快的 api.twitter.com，那会得出假阴性。改完保存即触发对比。";
        case PPPSectionAdvanced:
            return @"YouTube 主要使用 Cronet / QUIC 网络栈，不完全经过 NSURLSession。\n「阻断 QUIC」独立生效：拦掉 UDP/443，促使连接回退到 TCP。「低级 Socket 重定向」才接管 TCP 连接并以 SOCKS5 / HTTP CONNECT 转发，并把本机 DNS 结果反查为域名（ATYP=DOMAIN）交给代理远端解析。\n已验证组合：① SOCKS5 + 开启低级重定向 → 可看视频；② HTTP + 关闭低级重定向 → 可看视频（CFNetwork 发 CONNECT 域名:443 由代理解析）。\nSOCKS5 关闭低级重定向时，DNS 在本机解析、只把 IP 交给代理，被污染的地址会让视频失败；此时请改用 HTTP 或开启低级重定向。\n\n「视频代理转发（实验）」针对 X 这类由 AVFoundation 播放视频的 App：它既不读代理字典、也不经过可 hook 的 BSD socket，视频必然直连失败。开启后把 AVURLAsset 的 http(s) 改成自定义 scheme，由本插件的 NSURLSession（已注入代理）代为加载，支持 Range 拖动与 HLS。仅对开启后新打开的视频生效；若出现播放异常，关掉此开关即可完全恢复原行为。\n\n「卡顿缓解（连接池调优）」把每主机并发从 6 提到 12、开启管线化、超时压到 20s。实测对 X 基本无效：一批 10 个请求分散在 10 个不同域名，单主机并发从未到 6；且调优只在会话创建时写入，X 多数请求复用注入前就建好的会话。它治不了「一堆卡住 → 突然全通」。\n\n「域名短路（推荐）」才是对症手段：dev.20 日志显示业务域名（api.twitter.com / pbs.twimg.com / x.com 等）全部 0.5-1.5s 秒回，唯一的 >20s 是 grok.com（24.1s），外加 firebase / crashlytics / doubleclick / app-analytics 等遥测广告域名反复失败重试。它们占住代理的 HTTP CONNECT 隧道与上游队列，才是整批卡住的根源。开启后，命中黑名单的请求在 -resume 之前就被本地取消，App 收到 -999，请求根本不发送、不占隧道。默认黑名单已含这些域名，可自行编辑（逗号分隔，子串匹配）。即时生效，无需重启 App。代价：Grok / 广告 / 遥测相关功能会失效，属预期。\n\n根治建议：在代理服务端把 *.googleapis.com（firebaselogging / crashlytics）、doubleclick、googlesyndication、app-analytics-services.com、grok.com 设为 REJECT，所有设备都受益。";
        case PPPSectionDiagnostics:
            return [NSString stringWithFormat:
                    @"PerAppProxy v%@\n日志同时输出到设备控制台（过滤 [PerAppProxy]）。\n「深度连接观测」会记录请求最终结果（区分网络成功 / 4xx-5xx 业务错误 / -999 取消 / 结果未知）、TCP 连接是否经代理、DNS 耗时，并识别 WebSocket 长连接。\n⚠ 若出现闪退，先关闭此开关：它会同时停掉请求看门狗、连接观测、Ping 对照探测与启动诊断，只保留代理注入本身。\n点「连接统计」复制完整报告，内含「请求耗时」「本次判读」与「BSD socket 层覆盖率」结论。",
                    PPPFullVersionString()];
        default:
            return nil;
    }
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    [self syncFieldsToProfile];
    PPPSettings *settings = [PPPSettings shared];

    if ((PPPSection)indexPath.section == PPPSectionType) {
        settings.activeProfile.type = (PPPProxyType)indexPath.row;
        [settings publish];
        [self refreshStatuses];
        return;
    }

    if ((PPPSection)indexPath.section == PPPSectionStored) {
        NSInteger count = (NSInteger)settings.profiles.count;
        NSInteger addRow = 0;
        NSInteger shareRow = count + 1;
        if (indexPath.row == addRow) {
            [settings addProfile:[PPPProxyProfile blank]];   // publishes
            [self refreshStatuses];
            dispatch_async(dispatch_get_main_queue(), ^{ [self.serverField becomeFirstResponder]; });
        } else if (indexPath.row == shareRow) {
            [self shareProxyListFromCell:[tableView cellForRowAtIndexPath:indexPath]];
        } else {
            NSInteger index = indexPath.row - 1;
            if (index >= 0 && index < count) {
                settings.activeIndex = index;
                [settings publish];
                [self refreshStatuses];
            }
        }
        return;
    }

    if ((PPPSection)indexPath.section == PPPSectionDiagnostics) {
        if (indexPath.row == 2) {
            [UIPasteboard generalPasteboard].string = PPPLogDiagnosticsReport();
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已复制"
                                                                          message:@"诊断摘要已复制到剪贴板"
                                                                   preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        } else if (indexPath.row == 3) {
            PPPLogViewController *logVC = [[PPPLogViewController alloc] init];
            [self.navigationController pushViewController:logVC animated:YES];
        }
    }
}

#pragma mark - Actions

- (void)textDidChange:(UITextField *)field {
    [self syncFieldsToProfile];
    [self updateSaveButton];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

- (void)masterChanged:(UISwitch *)control {
    PPPSettings *settings = [PPPSettings shared];
    settings.enabled = control.on;
    [settings publish];
}

- (void)socketChanged:(UISwitch *)control {
    PPPSettings *settings = [PPPSettings shared];
    settings.socketHookEnabled = control.on;
    [settings publish];
}

- (void)quicChanged:(UISwitch *)control {
    PPPSettings *settings = [PPPSettings shared];
    settings.blockQUIC = control.on;
    [settings publish];
}

- (void)videoRelayChanged:(UISwitch *)control {
    PPPSettings *settings = [PPPSettings shared];
    settings.videoRelayEnabled = control.on;
    [settings publish];
    if (control.on) PPPAVRelayInstall();   // idempotent; hooks install once
    PPPLogWrite(PPPLogLevelInfo, @"diag", @"视频代理转发 %@%@",
                control.on ? @"开启" : @"关闭",
                control.on ? @"（仅对之后新打开的视频生效，请重新进入播放）"
                           : @"（恢复系统原生加载）");
}

- (void)tuningChanged:(UISwitch *)control {
    PPPSettings *settings = [PPPSettings shared];
    settings.connectionTuningEnabled = control.on;
    [settings publish];
    PPPLogWrite(PPPLogLevelInfo, @"diag", @"卡顿缓解（连接池调优）%@%@",
                control.on ? @"开启" : @"关闭",
                control.on ? @"（提高并发 / 缩短超时，仅对之后新建的会话生效，建议重启 App）"
                           : @"（恢复系统默认连接池）");
}

- (void)blockChanged:(UISwitch *)control {
    PPPSettings *settings = [PPPSettings shared];
    [self syncFieldsToProfile];
    settings.requestBlockEnabled = control.on;
    [settings publish];   // resume reads +current live: no app restart needed
    PPPRuntimeConfig *cfg = [PPPRuntimeConfig current];
    PPPLogWrite(PPPLogLevelInfo, @"diag",
                @"域名短路 %@ · %lu 条规则 · 即时生效（命中请求在 -resume 前取消，不发送、不占 CONNECT 隧道）%@",
                control.on ? @"开启" : @"关闭",
                (unsigned long)cfg.blockedHostPatterns.count,
                control.on ? @"；广告/遥测/AI 入口可能失效属预期" : @"");
}

- (void)verboseChanged:(UISwitch *)control {
    PPPSettings *settings = [PPPSettings shared];
    settings.verboseLogging = control.on;
    [settings publish];   // also flips PPPLogSetVerbose
}

- (void)observationChanged:(UISwitch *)control {
    PPPSettings *settings = [PPPSettings shared];
    settings.observationEnabled = control.on;
    [settings publish];   // publishes immediately; connect() reads it live
    PPPLogWrite(PPPLogLevelInfo, @"diag", @"深度连接观测 %@", control.on ? @"开启" : @"关闭");
}

- (void)infoTapped:(UIButton *)sender {
    NSInteger index = sender.tag;
    PPPSettings *settings = [PPPSettings shared];
    if (index >= (NSInteger)settings.profiles.count) return;
    PPPProxyProfile *profile = settings.profiles[index];

    NSString *message = [NSString stringWithFormat:
        @"%@\n服务器：%@\n端口：%ld\n认证：%@",
        profile.typeName, profile.host, (long)profile.port,
        profile.username.length ? profile.username : @"无"];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:[profile displayAddress]
                                                                  message:message
                                                           preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"复制代理地址" style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *action) {
        [UIPasteboard generalPasteboard].string = [NSString stringWithFormat:@"%@://%@",
                                                    [profile.typeName lowercaseString],
                                                    [profile displayAddress]];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"删除此代理" style:UIAlertActionStyleDestructive
                                             handler:^(UIAlertAction *action) {
        [[PPPSettings shared] removeProfileAtIndex:index];  // publishes
        [self refreshStatuses];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    PPPSafePresentActionSheet(self, sheet, sender, nil);
}

- (void)shareProxyListFromCell:(UITableViewCell *)cell {
    NSMutableArray *lines = [NSMutableArray array];
    for (PPPProxyProfile *profile in [PPPSettings shared].profiles) {
        [lines addObject:[NSString stringWithFormat:@"%@ %@", profile.typeName, [profile displayAddress]]];
    }
    UIActivityViewController *activity =
        [[UIActivityViewController alloc] initWithActivityItems:@[[lines componentsJoinedByString:@"\n"]]
                                        applicationActivities:nil];
    UIPopoverPresentationController *popover = activity.popoverPresentationController;
    if (popover) {
        UIView *source = (cell && cell.window) ? cell : self.view;
        popover.sourceView = source;
        popover.sourceRect = (source == cell)
            ? cell.bounds
            : CGRectMake(source.bounds.size.width / 2.0, source.bounds.size.height / 2.0, 1, 1);
    }
    [self presentViewController:activity animated:YES completion:nil];
}

- (void)saveTapped {
    [self.view endEditing:YES];
    [self syncFieldsToProfile];
    PPPSettings *settings = [PPPSettings shared];
    PPPProxyProfile *profile = settings.activeProfile;

    if (![profile isValid]) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"配置不完整"
                                                                      message:@"请填写有效的服务器地址和端口（1–65535）。"
                                                               preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    [settings save];   // persists + publishes the runtime snapshot
    PPPLogWrite(PPPLogLevelInfo, @"panel", @"保存配置: 代理 %@ -> %@ %@",
                settings.enabled ? @"ON" : @"OFF", profile.typeName, [profile displayAddress]);

    // NSURLSession copies its proxy dictionary at creation time. Changing
    // type / host / port cannot retroactively update sessions the app already
    // holds, which looks like "the proxy stopped working until I restarted".
    // Explain it instead of leaving the user guessing.
    if (PPPConfigChangedOnLastPublish() && !settings.socketHookEnabled) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"配置已更新"
            message:@"已建立的 NSURLSession 会继续沿用创建时的代理设置，切换代理类型 / 地址后不会即时生效。\n\n请重启应用（停用再启用插件）让会话重建；或开启「低级 Socket 重定向」——该层每次连接都读取最新配置，可即时生效。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            [PPPProxyPanel dismiss];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    [PPPProxyPanel dismiss];
}

- (void)closeTapped {
    [[PPPSettings shared] reload]; // discard unsaved edits + republish
    [PPPProxyPanel dismiss];
}

@end

#pragma mark - PPPProxyPanel (window management)

@implementation PPPProxyPanel

+ (void)present {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self present]; });
        return;
    }
    if (g_panelWindow) {
        PPPLogDebug(@"panel already visible");
        return;
    }

    UIWindowScene *scene = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *candidate in [UIApplication sharedApplication].connectedScenes) {
            if (candidate.activationState == UISceneActivationStateForegroundActive &&
                [candidate isKindOfClass:[UIWindowScene class]]) {
                scene = (UIWindowScene *)candidate;
                break;
            }
        }
    }

    UIWindow *window;
    if (scene) {
        window = [[UIWindow alloc] initWithWindowScene:scene];
    } else {
        window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    }
    window.frame = [UIScreen mainScreen].bounds;
    window.windowLevel = UIWindowLevelAlert + 100.0;
    window.backgroundColor = [UIColor clearColor];

    PPPProxyPanelViewController *controller = [[PPPProxyPanelViewController alloc] init];
    UINavigationController *navigation =
        [[UINavigationController alloc] initWithRootViewController:controller];
    window.rootViewController = navigation;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    g_previousKeyWindow = [UIApplication sharedApplication].keyWindow;
#pragma clang diagnostic pop
    [window makeKeyAndVisible];
    g_panelWindow = window;
    PPPLogWrite(PPPLogLevelInfo, @"panel", @"设置面板已打开 (v%@)", PPPFullVersionString());
}

+ (void)dismiss {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self dismiss]; });
        return;
    }
    UIWindow *window = g_panelWindow;
    g_panelWindow = nil;
    if (!window) return;

    window.hidden = YES;
    // Restore the host app as key window without triggering our gesture hook
    // again (it is idempotent, guarded by an associated-object marker).
    UIWindow *previous = g_previousKeyWindow;
    if (previous && !previous.hidden) [previous makeKeyAndVisible];
    PPPLogWrite(PPPLogLevelInfo, @"panel", @"设置面板已关闭");
}

@end
