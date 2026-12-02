#import "PPPProxyPanel.h"
#import "PPPSettings.h"
#import "PPPSocketHook.h"
#import "PPPLog.h"

typedef NS_ENUM(NSInteger, PPPSection) {
    PPPSectionMaster     = 0,
    PPPSectionType       = 1,
    PPPSectionConnection = 2,
    PPPSectionAuth       = 3,
    PPPSectionStored     = 4,
    PPPSectionAdvanced   = 5,
    PPPSectionCount      = 6,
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

#pragma mark - Panel view controller

@interface PPPProxyPanelViewController : UIViewController
    <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate>

@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UITextField *serverField;
@property (nonatomic, strong) UITextField *portField;
@property (nonatomic, strong) UITextField *userField;
@property (nonatomic, strong) UITextField *passField;
@property (nonatomic, strong) UISwitch *masterSwitch;
@property (nonatomic, strong) UISwitch *socketSwitch;
@property (nonatomic, strong) UISwitch *quicSwitch;
@property (nonatomic, strong) UIButton *saveButton;
@property (nonatomic, strong) NSMutableArray<NSString *> *statusLines;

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
    p.host = self.serverField.text ?: @"";
    p.port = [self.portField.text integerValue];
    p.username = self.userField.text ?: @"";
    p.password = self.passField.text ?: @"";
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
    self.statusLines = [NSMutableArray arrayWithCapacity:settings.profiles.count];
    for (PPPProxyProfile *p in settings.profiles) {
        [self.statusLines addObject:[p isValid]
            ? [NSString stringWithFormat:@"%@, 正在检查...", p.typeName]
            : @"未配置"];
    }
    [self.tableView reloadData];

    for (NSInteger index = 0; index < (NSInteger)settings.profiles.count; index++) {
        PPPProxyProfile *profile = settings.profiles[index];
        if (![profile isValid]) continue;
        __weak typeof(self) weakSelf = self;
        PPPMeasureProxyLatency(profile, ^(NSInteger milliseconds, BOOL reachable) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || index >= (NSInteger)self.statusLines.count) return;
            self.statusLines[index] = reachable
                ? [NSString stringWithFormat:@"已连接, Ping: %ld 毫秒", (long)milliseconds]
                : @"无法连接";
            [self.tableView reloadData];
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
    subtitle.font = [UIFont systemFontOfSize:13.0];
    subtitle.textColor = [status hasPrefix:@"已连接"] ? [UIColor systemBlueColor]
                                                      : [UIColor secondaryLabelColor];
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
                                  assign:^(UITextField *f) { self.serverField = f; }];
            } else {
                NSString *portText = active.port > 0
                    ? [NSString stringWithFormat:@"%ld", (long)active.port] : @"";
                [self addTextFieldToCell:cell placeholder:@"端口" text:portText
                            keyboardType:UIKeyboardTypeNumberPad secure:NO
                                  assign:^(UITextField *f) { self.portField = f; }];
            }
            break;
        }
        case PPPSectionAuth: {
            if (indexPath.row == 0) {
                [self addTextFieldToCell:cell placeholder:@"用户名" text:active.username
                            keyboardType:UIKeyboardTypeDefault secure:NO
                                  assign:^(UITextField *f) { self.userField = f; }];
            } else {
                [self addTextFieldToCell:cell placeholder:@"密码" text:active.password
                            keyboardType:UIKeyboardTypeDefault secure:YES
                                  assign:^(UITextField *f) { self.passField = f; }];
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
                cell.detailTextLabel.text = @"实验性";
                self.socketSwitch = [self switchInCell:cell on:settings.socketHookEnabled
                                                action:@selector(socketChanged:)];
            } else {
                cell.textLabel.text = @"阻断 QUIC (UDP/443)";
                self.quicSwitch = [self switchInCell:cell on:settings.blockQUIC
                                              action:@selector(quicChanged:)];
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
        case PPPSectionMaster:     return 1;
        case PPPSectionType:       return 3;
        case PPPSectionConnection: return 2;
        case PPPSectionAuth:       return 2;
        case PPPSectionStored:     return (NSInteger)[PPPSettings shared].profiles.count + 2;
        case PPPSectionAdvanced:   return 2;
        case PPPSectionCount:      return 0;
    }
    return 0;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    // The table is tiny (< 15 rows); fresh cells avoid any reuse-state bugs.
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                                  reuseIdentifier:[NSUUID UUID].UUIDString];
    [self configureCell:cell atIndexPath:indexPath];
    return cell;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch ((PPPSection)section) {
        case PPPSectionType:       return @"代理类型";
        case PPPSectionConnection: return @"连接信息";
        case PPPSectionAuth:       return @"认证信息（可选）";
        case PPPSectionStored:     return @"已存代理";
        case PPPSectionAdvanced:   return @"高级";
        default:                   return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch ((PPPSection)section) {
        case PPPSectionMaster:
            return @"代理设置仅对当前应用生效，双指长按可随时重新打开此面板。";
        case PPPSectionAdvanced:
            return @"YouTube 主要使用 Cronet / QUIC 网络栈，不完全经过 NSURLSession。低级重定向会接管 TCP 连接并以 SOCKS5 或 HTTP CONNECT 转发；QUIC 走 UDP 无法经 TCP 代理转发，阻断 UDP/443 可促使其回退到 TCP。该模式可能与部分应用冲突，默认关闭。";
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
        [self refreshStatuses];
        return;
    }

    if ((PPPSection)indexPath.section == PPPSectionStored) {
        NSInteger count = (NSInteger)settings.profiles.count;
        NSInteger addRow = 0;
        NSInteger shareRow = count + 1;
        if (indexPath.row == addRow) {
            [settings addProfile:[PPPProxyProfile blank]];
            [self refreshStatuses];
            dispatch_async(dispatch_get_main_queue(), ^{ [self.serverField becomeFirstResponder]; });
        } else if (indexPath.row == shareRow) {
            [self shareProxyListFromCell:[tableView cellForRowAtIndexPath:indexPath]];
        } else {
            NSInteger index = indexPath.row - 1;
            if (index >= 0 && index < count) {
                settings.activeIndex = index;
                [self refreshStatuses];
            }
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
    [PPPSettings shared].enabled = control.on;
}

- (void)socketChanged:(UISwitch *)control {
    [PPPSettings shared].socketHookEnabled = control.on;
}

- (void)quicChanged:(UISwitch *)control {
    [PPPSettings shared].blockQUIC = control.on;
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
        [[PPPSettings shared] removeProfileAtIndex:index];
        [self refreshStatuses];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = sender;
    sheet.popoverPresentationController.sourceRect = sender.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)shareProxyListFromCell:(UITableViewCell *)cell {
    NSMutableArray *lines = [NSMutableArray array];
    for (PPPProxyProfile *profile in [PPPSettings shared].profiles) {
        [lines addObject:[NSString stringWithFormat:@"%@ %@", profile.typeName, [profile displayAddress]]];
    }
    UIActivityViewController *activity =
        [[UIActivityViewController alloc] initWithActivityItems:@[[lines componentsJoinedByString:@"\n"]]
                                        applicationActivities:nil];
    activity.popoverPresentationController.sourceView = cell;
    activity.popoverPresentationController.sourceRect = cell.bounds;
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

    [settings save];
    PPPLog(@"proxy %@ -> %@ %@", settings.enabled ? @"ON" : @"OFF",
           profile.typeName, [profile displayAddress]);
    [PPPProxyPanel dismiss];
}

- (void)closeTapped {
    [[PPPSettings shared] reload]; // discard unsaved edits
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
        PPPLog(@"panel already visible");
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

    g_previousKeyWindow = [UIApplication sharedApplication].keyWindow;
    [window makeKeyAndVisible];
    g_panelWindow = window;
    PPPLog(@"settings panel presented");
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
    PPPLog(@"settings panel dismissed");
}

@end
