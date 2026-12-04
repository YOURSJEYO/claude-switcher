# Claude 账号切换器 - Windows 界面 (WPF, Beta)
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase

$BASE = "$env:USERPROFILE\.claude-switcher"
$CORE = "$BASE\claude-switch.ps1"

$comboBoxStyles = @"
        <Style TargetType="ComboBox">
            <Setter Property="Background" Value="#FF162238"/>
            <Setter Property="Foreground" Value="#FFE6EDF7"/>
            <Setter Property="BorderBrush" Value="#FF2A3952"/>
            <Setter Property="Padding" Value="10,6"/>
            <Setter Property="SnapsToDevicePixels" Value="True"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBox">
                        <Grid>
                            <ToggleButton Focusable="False" ClickMode="Press"
                                          Background="{TemplateBinding Background}"
                                          BorderBrush="{TemplateBinding BorderBrush}"
                                          BorderThickness="1"
                                          IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                                <ToggleButton.Template>
                                    <ControlTemplate TargetType="ToggleButton">
                                        <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="8">
                                            <Path HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,12,0" Data="M0,0 L4,4 L8,0" Stroke="#FF9AA9BF" StrokeThickness="1.4"/>
                                        </Border>
                                    </ControlTemplate>
                                </ToggleButton.Template>
                            </ToggleButton>
                            <ContentPresenter IsHitTestVisible="False" Margin="12,6,28,6" VerticalAlignment="Center" HorizontalAlignment="Left"
                                              Content="{TemplateBinding SelectionBoxItem}"
                                              ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}"
                                              ContentTemplateSelector="{TemplateBinding ItemTemplateSelector}"
                                              TextElement.Foreground="{TemplateBinding Foreground}"/>
                            <Popup Placement="Bottom" IsOpen="{TemplateBinding IsDropDownOpen}" AllowsTransparency="True" Focusable="False" PopupAnimation="Slide">
                                <Border Background="#FF162238" BorderBrush="#FF2A3952" BorderThickness="1" CornerRadius="8" MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}" MaxHeight="280" Margin="0,4,0,0">
                                    <ScrollViewer>
                                        <ItemsPresenter/>
                                    </ScrollViewer>
                                </Border>
                            </Popup>
                        </Grid>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter Property="Background" Value="#FF101827"/>
                                <Setter Property="Foreground" Value="#FF6B7280"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style TargetType="ComboBoxItem">
            <Setter Property="Foreground" Value="#FFE6EDF7"/>
            <Setter Property="Background" Value="#FF162238"/>
            <Setter Property="Padding" Value="10,8"/>
            <Setter Property="HorizontalContentAlignment" Value="Left"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBoxItem">
                        <Border Background="{TemplateBinding Background}" Padding="{TemplateBinding Padding}">
                            <ContentPresenter TextElement.Foreground="{TemplateBinding Foreground}"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsHighlighted" Value="True">
                                <Setter Property="Background" Value="#FF1D2C46"/>
                            </Trigger>
                            <Trigger Property="IsSelected" Value="True">
                                <Setter Property="Background" Value="#FF1D4ED8"/>
                                <Setter Property="Foreground" Value="#FFE6EDF7"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter Property="Background" Value="#FF101827"/>
                                <Setter Property="Foreground" Value="#FF6B7280"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
"@

$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Claude 账号切换器" Width="1100" Height="900" MinWidth="680" MinHeight="700" ResizeMode="CanResize"
        WindowStartupLocation="CenterScreen" Background="#FF0B1120" Foreground="#FFF4F7FB" FontFamily="Segoe UI">
    <Window.Resources>
        <!-- 已批准方向：专业深色、224px 侧栏、卡片式账号与环境总览。 -->
        <SolidColorBrush x:Key="CardBrush" Color="#FF131E31"/>
        <SolidColorBrush x:Key="LineBrush" Color="#FF2A3952"/>
        <SolidColorBrush x:Key="MutedBrush" Color="#FF9AA9BF"/>
        <Style x:Key="CardStyle" TargetType="Border">
            <Setter Property="Background" Value="{StaticResource CardBrush}"/>
            <Setter Property="BorderBrush" Value="{StaticResource LineBrush}"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="CornerRadius" Value="14"/>
        </Style>
        <Style TargetType="Button">
            <Setter Property="Foreground" Value="#FFE6EDF7"/>
            <Setter Property="Background" Value="#FF162238"/>
            <Setter Property="BorderBrush" Value="#FF2A3952"/>
            <Setter Property="BorderThickness" Value="1"/>
            <Setter Property="Padding" Value="14,9"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="MinHeight" Value="38"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="ButtonBorder" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="8" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"
                                              RecognizesAccessKey="True"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="ButtonBorder" Property="BorderBrush" Value="#FF60A5FA"/>
                                <Setter TargetName="ButtonBorder" Property="Background" Value="#FF1D2C46"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="ButtonBorder" Property="Background" Value="#FF101B2D"/>
                            </Trigger>
                            <Trigger Property="IsKeyboardFocused" Value="True">
                                <Setter TargetName="ButtonBorder" Property="BorderBrush" Value="#FFFBBE24"/>
                                <Setter TargetName="ButtonBorder" Property="BorderThickness" Value="3"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="ButtonBorder" Property="Opacity" Value="0.55"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="AccentButton" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
            <Setter Property="Background" Value="#FF2563EB"/>
            <Setter Property="BorderBrush" Value="#FF3B82F6"/>
            <Setter Property="Foreground" Value="White"/>
        </Style>
        <Style x:Key="NavButton" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="BorderBrush" Value="Transparent"/>
            <Setter Property="Foreground" Value="#FF9AA9BF"/>
            <Setter Property="HorizontalContentAlignment" Value="Left"/>
            <Setter Property="Padding" Value="13,10"/>
        </Style>
        <Style x:Key="AccountButton" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
            <Setter Property="Background" Value="#FF131E31"/>
            <Setter Property="BorderBrush" Value="#FF2A3952"/>
            <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
            <Setter Property="Padding" Value="14"/>
            <Setter Property="MinHeight" Value="126"/>
        </Style>
        <Style TargetType="ListBoxItem">
            <Setter Property="HorizontalContentAlignment" Value="Stretch"/><Setter Property="Focusable" Value="False"/>
            <Setter Property="Padding" Value="0"/>
        </Style>
        $comboBoxStyles
        <Style TargetType="PasswordBox">
            <Setter Property="Background" Value="#14FFFFFF"/><Setter Property="Foreground" Value="White"/>
            <Setter Property="BorderBrush" Value="#33FFFFFF"/><Setter Property="Padding" Value="10,8"/>
        </Style>
        <Style TargetType="TextBox">
            <Setter Property="Background" Value="#14FFFFFF"/><Setter Property="Foreground" Value="White"/>
            <Setter Property="BorderBrush" Value="#33FFFFFF"/><Setter Property="Padding" Value="10,8"/>
            <Setter Property="CaretBrush" Value="White"/><Setter Property="SelectionBrush" Value="#FF2563EB"/>
        </Style>
    </Window.Resources>
    <Grid x:Name="MainLayout">
        <Grid.ColumnDefinitions><ColumnDefinition Width="224"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
        <Border x:Name="Sidebar" Grid.Column="0" Background="#FF0F172A" BorderBrush="#FF22304A" BorderThickness="0,0,1,0">
            <Grid Margin="18,26,18,22">
                <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
                <Grid Grid.Row="0" Margin="6,0,0,30">
                    <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                    <Border Width="42" Height="42" CornerRadius="12" Background="#FF1D4ED8">
                        <TextBlock Text="CS" HorizontalAlignment="Center" VerticalAlignment="Center" FontSize="16" FontWeight="Bold"/>
                    </Border>
                    <StackPanel x:Name="BrandDescription" Grid.Column="1" Margin="11,0,0,0" VerticalAlignment="Center">
                        <TextBlock Text="Claude 切换器" FontSize="15" FontWeight="Bold"/>
                        <TextBlock Text="Windows · 账号安全中心" FontSize="10" Foreground="{StaticResource MutedBrush}" Margin="0,3,0,0"/>
                    </StackPanel>
                </Grid>
                <StackPanel x:Name="NavigationPanel" Grid.Row="1">
                    <Border Background="#FF1D2C46" BorderBrush="#FF60A5FA" BorderThickness="3,0,0,0" CornerRadius="8" Padding="13,11" Margin="0,0,0,6">
                        <StackPanel>
                            <TextBlock x:Name="ActiveNavLabel" Text="账号与环境" FontWeight="SemiBold"/>
                            <TextBlock x:Name="ActiveNavCompactLabel" Text="账" FontWeight="SemiBold" Visibility="Collapsed" HorizontalAlignment="Center"/>
                        </StackPanel>
                    </Border>
                    <Button x:Name="BtnTools" Style="{StaticResource NavButton}" HorizontalAlignment="Stretch" Margin="0,0,0,6" ToolTip="指纹体检、CLI 体检、安全链接与快照迁移">
                        <StackPanel>
                            <TextBlock x:Name="NavToolsLabel" Text="维护工具"/>
                            <TextBlock x:Name="NavToolsCompactLabel" Text="工" Visibility="Collapsed" HorizontalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                    <Button x:Name="BtnSettings" Style="{StaticResource NavButton}" HorizontalAlignment="Stretch" ToolTip="检查设置与脱敏诊断日志">
                        <StackPanel>
                            <TextBlock x:Name="NavSettingsLabel" Text="检查设置"/>
                            <TextBlock x:Name="NavSettingsCompactLabel" Text="设" Visibility="Collapsed" HorizontalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                </StackPanel>
                <Border x:Name="GuardCard" Grid.Row="2" VerticalAlignment="Bottom" Background="#FF122438" BorderBrush="#FF24415E" BorderThickness="1" CornerRadius="12" Padding="14">
                    <StackPanel>
                        <StackPanel Orientation="Horizontal">
                            <Ellipse x:Name="GuardStatusDot" Width="7" Height="7" Fill="#FFFBBE24" VerticalAlignment="Center" Margin="0,0,8,0"/>
                            <TextBlock Text="保镖与 Kill-Switch" FontSize="12" FontWeight="SemiBold"/>
                        </StackPanel>
                        <TextBlock Text="网络异常时自动终止受保护进程" FontSize="11" Foreground="{StaticResource MutedBrush}" TextWrapping="Wrap" Margin="0,8,0,0"/>
                        <TextBlock Text="运行状态以环境检查结果为准" FontSize="10" Foreground="#FF7F93AD" TextWrapping="Wrap" Margin="0,5,0,0"/>
                    </StackPanel>
                </Border>
            </Grid>
        </Border>
        <ScrollViewer Grid.Column="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
            <StackPanel Margin="30,28,30,24">
                <Grid x:Name="HeaderGrid" Margin="0,0,0,24">
                    <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                    <StackPanel x:Name="HeaderTitle" VerticalAlignment="Center" Margin="0,0,18,0">
                        <TextBlock Text="ACCOUNT &amp; ENVIRONMENT" FontSize="10" FontWeight="Bold" Foreground="#FF60A5FA"/>
                        <TextBlock Text="账号与环境" FontSize="26" FontWeight="Bold" Margin="0,5,0,0"/>
                        <StackPanel Orientation="Horizontal" Margin="0,7,0,0">
                            <TextBlock Text="当前账号" FontSize="12" Foreground="{StaticResource MutedBrush}"/>
                            <TextBlock x:Name="CurrentAccount" Text="?" FontSize="12" FontWeight="Bold" Foreground="#FF93C5FD" Margin="6,0,0,0"/>
                        </StackPanel>
                    </StackPanel>
                    <StackPanel x:Name="HeaderActions" Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                        <Button x:Name="BtnRefresh" Content="重新检查" Margin="0,0,10,0" ToolTip="重新执行完整环境检查"/>
                        <Button x:Name="BtnFix" Content="一键修复" Style="{StaticResource AccentButton}" ToolTip="修复代理、时区、IPv6 与保镖，可能需要管理员授权"/>
                    </StackPanel>
                </Grid>
                <Grid x:Name="HeroGrid" Margin="0,0,0,22">
                    <Grid.ColumnDefinitions><ColumnDefinition Width="3*"/><ColumnDefinition Width="16"/><ColumnDefinition Width="2*"/></Grid.ColumnDefinitions>
                    <Border x:Name="StatusCard" Grid.Column="0" Style="{StaticResource CardStyle}" Padding="20">
                        <Grid>
                            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                            <Border x:Name="StatusIconBorder" Width="46" Height="46" CornerRadius="12" Background="#33F59E0B" VerticalAlignment="Center" Margin="0,0,14,0">
                                <TextBlock x:Name="StatusIcon" Text="…" Foreground="#FFFBBE24" FontSize="23" FontWeight="Bold" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                            </Border>
                            <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="0,0,12,0">
                                <TextBlock Text="环境安全状态" FontSize="16" FontWeight="SemiBold"/>
                                <TextBlock Text="18 项检查 · 硬性项必须通过" FontSize="11" Foreground="{StaticResource MutedBrush}" TextWrapping="Wrap" Margin="0,4,0,0"/>
                            </StackPanel>
                            <Border x:Name="StatusPill" Grid.Column="2" VerticalAlignment="Center" Padding="10,5" CornerRadius="12" Background="#33F59E0B">
                                <TextBlock x:Name="StatusText" Text="等待检查" FontSize="11" FontWeight="Bold" Foreground="#FFFBBE24"/>
                            </Border>
                        </Grid>
                    </Border>
                    <Border x:Name="ProxyCard" Grid.Column="2" Style="{StaticResource CardStyle}" Padding="18">
                        <StackPanel VerticalAlignment="Center">
                            <TextBlock Text="代理客户端" FontSize="11" FontWeight="SemiBold" Foreground="{StaticResource MutedBrush}"/>
                            <ComboBox x:Name="ProxyClient" MinHeight="36" Margin="0,9,0,0" IsEnabled="False" ToolTip="选择实际使用的代理客户端">
                                <ComboBoxItem Content="Clash Verge" Tag="clash-verge"/><ComboBoxItem Content="FlClash" Tag="flclash"/>
                                <ComboBoxItem Content="sing-box" Tag="sing-box"/><ComboBoxItem Content="ClashX" Tag="clashx"/>
                                <ComboBoxItem Content="Surge" Tag="surge"/><ComboBoxItem Content="WireGuard" Tag="wireguard"/>
                                <ComboBoxItem Content="其他 TUN 客户端" Tag="other"/><ComboBoxItem Content="自动识别" Tag="auto"/>
                            </ComboBox>
                            <TextBlock Text="FlClash 控制端口" FontSize="11" FontWeight="SemiBold" Foreground="{StaticResource MutedBrush}" Margin="0,12,0,0"/>
                            <TextBox x:Name="FlClashPort" MinHeight="34" Margin="0,6,0,0" ToolTip="留空表示自动发现。可填 9090 或 127.0.0.1:9090，只接受本机地址"/>
                            <TextBlock Text="切换后自动重新检查" FontSize="10" Foreground="{StaticResource MutedBrush}" Margin="0,8,0,0"/>
                        </StackPanel>
                    </Border>
                </Grid>
                <Grid Margin="0,0,0,12">
                    <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                    <TextBlock Text="账号快照" FontSize="16" FontWeight="SemiBold" VerticalAlignment="Center"/>
                    <TextBlock Grid.Column="1" Text="切换前自动重新审计并归档当前身份" FontSize="11" Foreground="{StaticResource MutedBrush}" VerticalAlignment="Center"/>
                </Grid>
                <Grid x:Name="AccountGrid" Margin="0,0,0,10">
                    <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/><ColumnDefinition/></Grid.ColumnDefinitions>
                    <Button x:Name="BtnA" Grid.Column="0" Style="{StaticResource AccountButton}" Margin="0,0,12,12" IsEnabled="False" ToolTip="切换或初始化账号 A">
                        <StackPanel>
                            <Border Width="32" Height="32" CornerRadius="9" Background="#FF22324C" HorizontalAlignment="Left" Margin="0,0,0,13">
                                <TextBlock Text="A" FontWeight="Bold" Foreground="#FFC8D7EE" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                            </Border>
                            <TextBlock Text="账号 A" FontSize="14" FontWeight="SemiBold"/>
                            <TextBlock x:Name="AccountASubtitle" Text="未初始化" FontSize="10" Foreground="{StaticResource MutedBrush}" TextWrapping="Wrap" Margin="0,4,0,0"/>
                        </StackPanel>
                    </Button>
                    <Button x:Name="BtnB" Grid.Column="1" Style="{StaticResource AccountButton}" Margin="0,0,12,12" IsEnabled="False" ToolTip="切换或初始化账号 B">
                        <StackPanel>
                            <Border Width="32" Height="32" CornerRadius="9" Background="#FF22324C" HorizontalAlignment="Left" Margin="0,0,0,13">
                                <TextBlock Text="B" FontWeight="Bold" Foreground="#FFC8D7EE" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                            </Border>
                            <TextBlock Text="账号 B" FontSize="14" FontWeight="SemiBold"/>
                            <TextBlock x:Name="AccountBSubtitle" Text="未初始化" FontSize="10" Foreground="{StaticResource MutedBrush}" TextWrapping="Wrap" Margin="0,4,0,0"/>
                        </StackPanel>
                    </Button>
                    <Button x:Name="BtnC" Grid.Column="2" Style="{StaticResource AccountButton}" Margin="0,0,12,12" IsEnabled="False" ToolTip="切换或初始化账号 C">
                        <StackPanel>
                            <Border Width="32" Height="32" CornerRadius="9" Background="#FF22324C" HorizontalAlignment="Left" Margin="0,0,0,13">
                                <TextBlock Text="C" FontWeight="Bold" Foreground="#FFC8D7EE" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                            </Border>
                            <TextBlock Text="账号 C" FontSize="14" FontWeight="SemiBold"/>
                            <TextBlock x:Name="AccountCSubtitle" Text="未初始化" FontSize="10" Foreground="{StaticResource MutedBrush}" TextWrapping="Wrap" Margin="0,4,0,0"/>
                        </StackPanel>
                    </Button>
                    <Button x:Name="BtnD" Grid.Column="3" Style="{StaticResource AccountButton}" Margin="0,0,12,12" IsEnabled="False" ToolTip="切换或初始化账号 D">
                        <StackPanel>
                            <Border Width="32" Height="32" CornerRadius="9" Background="#FF22324C" HorizontalAlignment="Left" Margin="0,0,0,13">
                                <TextBlock Text="D" FontWeight="Bold" Foreground="#FFC8D7EE" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                            </Border>
                            <TextBlock Text="账号 D" FontSize="14" FontWeight="SemiBold"/>
                            <TextBlock x:Name="AccountDSubtitle" Text="未初始化" FontSize="10" Foreground="{StaticResource MutedBrush}" TextWrapping="Wrap" Margin="0,4,0,0"/>
                        </StackPanel>
                    </Button>
                </Grid>
                <Grid x:Name="BottomGrid">
                    <Grid.ColumnDefinitions><ColumnDefinition Width="3*"/><ColumnDefinition Width="16"/><ColumnDefinition Width="2*"/></Grid.ColumnDefinitions>
                    <Border Grid.Column="0" Background="{StaticResource CardBrush}" BorderBrush="{StaticResource LineBrush}" BorderThickness="1" CornerRadius="14" Padding="18,16">
                        <StackPanel>
                            <Grid Margin="0,0,0,8">
                                <TextBlock Text="环境检查" FontSize="15" FontWeight="SemiBold"/>
                                <TextBlock Text="全部 18 项" FontSize="10" Foreground="{StaticResource MutedBrush}" HorizontalAlignment="Right" VerticalAlignment="Center"/>
                            </Grid>
                            <ListBox x:Name="CheckList" Background="Transparent" BorderThickness="0" Foreground="#FFE6EDF7" FontSize="11">
                                <ListBox.ItemTemplate>
                                    <DataTemplate>
                                        <Border BorderBrush="#FF223049" BorderThickness="0,0,0,1" Padding="3,7">
                                            <Grid>
                                                <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                                                <TextBlock Text="{Binding Name}" VerticalAlignment="Center" Margin="0,0,10,0"/>
                                                <TextBlock Grid.Column="1" Text="{Binding Detail}" VerticalAlignment="Center" HorizontalAlignment="Right" Foreground="{StaticResource MutedBrush}" FontSize="10" TextTrimming="CharacterEllipsis" ToolTip="{Binding Detail}" Margin="0,0,10,0"/>
                                                <TextBlock Grid.Column="2" Text="{Binding StateText}" MinWidth="30" TextAlignment="Right" VerticalAlignment="Center" Foreground="{Binding Color}" FontSize="10" FontWeight="Bold"/>
                                            </Grid>
                                        </Border>
                                    </DataTemplate>
                                </ListBox.ItemTemplate>
                            </ListBox>
                        </StackPanel>
                    </Border>
                    <StackPanel x:Name="BottomSidePanel" Grid.Column="2">
                        <Border Background="{StaticResource CardBrush}" BorderBrush="{StaticResource LineBrush}" BorderThickness="1" CornerRadius="14" Padding="18" Margin="0,0,0,16">
                            <StackPanel>
                                <TextBlock Text="维护工具" FontSize="15" FontWeight="SemiBold"/>
                                <TextBlock Text="设备指纹体检 · Claude Code CLI 体检" FontSize="11" Foreground="#FFC4D0E1" TextWrapping="Wrap" Margin="0,12,0,0"/>
                                <TextBlock Text="隔离浏览器 · 出口地区适配 · 加密快照迁移" FontSize="11" Foreground="#FFC4D0E1" TextWrapping="Wrap" Margin="0,7,0,0"/>
                                <TextBlock Text="从左侧「维护工具」进入" FontSize="10" Foreground="{StaticResource MutedBrush}" Margin="0,12,0,0"/>
                            </StackPanel>
                        </Border>
                        <Border Background="{StaticResource CardBrush}" BorderBrush="{StaticResource LineBrush}" BorderThickness="1" CornerRadius="14" Padding="18">
                            <StackPanel>
                                <TextBlock Text="最近状态" FontSize="15" FontWeight="SemiBold"/>
                                <TextBlock x:Name="Banner" Text="" FontSize="11" Foreground="#FF93C5FD" TextWrapping="Wrap" Margin="0,10,0,0"/>
                                <Border x:Name="UpdateBar" Visibility="Collapsed" CornerRadius="8" Background="#FF172F51" BorderBrush="#FF27507F" BorderThickness="1" Padding="10" Margin="0,10,0,0">
                                    <StackPanel>
                                        <TextBlock x:Name="UpdateText" Text="" FontSize="11" Foreground="#FFE0E7FF" TextWrapping="Wrap"/>
                                        <StackPanel Orientation="Horizontal" Margin="0,9,0,0">
                                            <Button x:Name="BtnUpdate" Content="一键更新" Padding="10,5" Margin="0,0,6,0" FontSize="11" Style="{StaticResource AccentButton}"/>
                                            <Button x:Name="BtnLater" Content="稍后" Padding="10,5" FontSize="11"/>
                                        </StackPanel>
                                    </StackPanel>
                                </Border>
                            </StackPanel>
                        </Border>
                    </StackPanel>
                </Grid>
                <Grid Margin="0,18,0,0">
                    <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                    <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                        <Button x:Name="BtnDiagnostics" Content="导出诊断" Padding="10,6" FontSize="11" ToolTip="只导出脱敏日志和状态"/>
                        <TextBlock Text="仅导出脱敏日志和状态" FontSize="10" Foreground="#FF64748B" VerticalAlignment="Center" Margin="10,0,0,0"/>
                    </StackPanel>
                    <Button x:Name="BtnCheckUpdate" Grid.Column="1" Content="检查更新" Padding="10,6" FontSize="11"/>
                </Grid>
            </StackPanel>
        </ScrollViewer>
    </Grid>
</Window>
"@

$reader = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
$win = [Windows.Markup.XamlReader]::Load($reader)
$rows = New-Object System.Collections.ObjectModel.ObservableCollection[Object]
$win.FindName('CheckList').ItemsSource = $rows
$checkNames = @('代理内核','TUN网卡','出口IP','IP一致','时区','地区','IPv6','DNS','WebRTC','保镖','规则置顶','客户端语言','ASN属性','生态可达性','IP纯净度','IP代理标记','IP机房属性','IP黑名单')
$clientModes = @('clash-verge','flclash','sing-box','clashx','surge','wireguard','other','auto')
$script:isBusy = $false
$script:environmentReady = $false
$script:currentClient = ''
$script:currentAccount = 'none'
$script:archivedAccounts = @()
$script:suppressClientEvent = $false
$script:suppressPortEvent = $false
$script:portLoaded = $false
$script:uiJob = $null
$script:uiTimer = $null
$script:uiOperation = ''
$script:activeToolOutput = $null

function Set-Status($text, $color) {
    $win.FindName('StatusText').Text = $text
    $win.FindName('StatusText').Foreground = New-Object System.Windows.Media.SolidColorBrush $color
    if ($color.G -gt $color.R -and $color.G -ge $color.B) {
        $icon = '✓'; $foreground = '#FF34D399'; $background = '#FF103A37'; $pill = '#3322C55E'
    } elseif ($color.R -gt 0xC8 -and $color.G -ge 0x64 -and $color.G -lt 0xC8 -and $color.B -lt 0x64) {
        $icon = '…'; $foreground = '#FFFBBE24'; $background = '#33F59E0B'; $pill = '#33F59E0B'
    } elseif ($color.R -gt $color.G -and $color.R -gt $color.B) {
        $icon = '!'; $foreground = '#FFF87171'; $background = '#33F87171'; $pill = '#33F87171'
    } else {
        $icon = '…'; $foreground = '#FF60A5FA'; $background = '#3360A5FA'; $pill = '#3360A5FA'
    }
    $win.FindName('StatusIcon').Text = $icon
    $win.FindName('StatusIcon').Foreground = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($foreground))
    $win.FindName('StatusIconBorder').Background = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($background))
    $win.FindName('StatusPill').Background = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($pill))
    $win.FindName('GuardStatusDot').Fill = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($foreground))
}
function Set-Banner([string]$text, [string]$kind = 'info') {
    $colors = @{ info = '#FF93C5FD'; success = '#FF4ADE80'; warn = '#FFFBBE24'; error = '#FFF87171' }
    $win.FindName('Banner').Text = $text
    $win.FindName('Banner').Foreground = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($colors[$kind]))
}
function Set-Busy([bool]$busy) {
    $script:isBusy = $busy
    foreach ($name in @('BtnFix','BtnRefresh','BtnTools','BtnSettings','BtnDiagnostics')) { $win.FindName($name).IsEnabled = -not $busy }
    foreach ($name in @('BtnA','BtnB','BtnC','BtnD')) { $win.FindName($name).IsEnabled = (-not $busy -and $script:environmentReady) }
    $win.FindName('ProxyClient').IsEnabled = (-not $busy -and [bool]$script:currentClient)
    $win.FindName('FlClashPort').IsEnabled = -not $busy
    $win.FindName('BtnCheckUpdate').IsEnabled = (-not $busy -and -not $script:updateRunning)
}
function Invoke-Core([string[]]$coreArgs) {
    $script:lastCoreExit = 1
    if ($PSVersionTable.PSVersion.Major -ge 7) { $PSNativeCommandArgumentPassing = 'Legacy' }
    $quotedArgs = @($coreArgs | ForEach-Object { Quote-UiArgument ([string]$_) })
    # 核心脚本把 stdout 设成 UTF-8 再写输出(JSON 里含中文检查项名)。GUI 由托盘、
    # 计划任务或双击启动时,父进程控制台是系统默认代码页(中文 Windows 是 GBK/936),
    # 用 GBK 去解 UTF-8 字节会把「生态可达性」这类中文解成乱码,ConvertFrom-Json
    # 直接失败,弹「检查设置格式无效」。调用子进程期间把父进程 OutputEncoding 临时
    # 切成 UTF-8,读完恢复 —— 和核心脚本读 sqlite/python 输出前设 UTF-8 是同一套约定。
    $prevEnc = $null
    try { $prevEnc = [Console]::OutputEncoding } catch {}
    try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
    $out = $null
    try {
        $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $CORE @quotedArgs 2>$null
        $script:lastCoreExit = $LASTEXITCODE
    } finally {
        if ($null -ne $prevEnc) { try { [Console]::OutputEncoding = $prevEnc } catch {} }
    }
    return ($out | Out-String).Trim()
}
function Quote-UiArgument([string]$Argument) {
    if ($Argument.Length -eq 0) { return '""' }
    if ($Argument -notmatch '[\s"]') { return $Argument }
    $result = New-Object System.Text.StringBuilder
    [void]$result.Append('"'); $slashes = 0
    foreach ($char in $Argument.ToCharArray()) {
        if ($char -eq [char]92) { $slashes++; continue }
        if ($char -eq '"') { [void]$result.Append(('\' * ($slashes * 2 + 1))); [void]$result.Append('"'); $slashes = 0; continue }
        if ($slashes) { [void]$result.Append(('\' * $slashes)); $slashes = 0 }
        [void]$result.Append($char)
    }
    [void]$result.Append(('\' * ($slashes * 2))); [void]$result.Append('"')
    return $result.ToString()
}
function Start-UiOperation([string]$Operation, [scriptblock]$Work, [object[]]$Arguments = @()) {
    if ($script:isBusy) { return $false }
    Set-Busy $true
    $script:uiOperation = $Operation
    try { $script:uiJob = Start-Job -ScriptBlock $Work -ArgumentList $Arguments } catch {
        Set-Busy $false; Set-Banner "无法启动后台任务：$($_.Exception.Message)" 'error'; return $false
    }
    $script:uiTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:uiTimer.Interval = [TimeSpan]::FromMilliseconds(400)
    $script:uiTimer.Add_Tick({
        if (-not $script:uiJob) { $script:uiTimer.Stop(); return }
        $state = $script:uiJob.State
        if ($state -notin @('Completed','Failed','Stopped')) { return }
        $script:uiTimer.Stop()
        $result = Receive-Job $script:uiJob -ErrorAction SilentlyContinue | Select-Object -Last 1
        Remove-Job $script:uiJob -Force -ErrorAction SilentlyContinue
        $script:uiJob = $null
        $operation = $script:uiOperation
        Set-Busy $false
        Complete-UiOperation $operation $result
    })
    $script:uiTimer.Start()
    return $true
}
function Start-CommandOperation([string]$Operation, [string[]]$CoreArgs, [string]$Secret = $null) {
    $work = {
        param($core, [string[]]$commandArgs, [string]$inputText)
        try {
            $allArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$core) + $commandArgs
            $quoted = @($allArgs | ForEach-Object {
                $arg = [string]$_
                if ($arg.Length -eq 0) { '""' } elseif ($arg -notmatch '[\s"]') { $arg } else {
                    $sb = New-Object System.Text.StringBuilder; [void]$sb.Append('"'); $slashes = 0
                    foreach ($char in $arg.ToCharArray()) {
                        if ($char -eq [char]92) { $slashes++; continue }
                        if ($char -eq '"') { [void]$sb.Append(('\' * ($slashes * 2 + 1))); [void]$sb.Append('"'); $slashes = 0; continue }
                        if ($slashes) { [void]$sb.Append(('\' * $slashes)); $slashes = 0 }
                        [void]$sb.Append($char)
                    }
                    [void]$sb.Append(('\' * ($slashes * 2))); [void]$sb.Append('"'); $sb.ToString()
                }
            })
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = 'powershell.exe'; $psi.Arguments = $quoted -join ' '
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
            $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
            if ($null -ne $inputText) { $psi.RedirectStandardInput = $true }
            $process = [System.Diagnostics.Process]::Start($psi)
            if ($null -ne $inputText) { $process.StandardInput.WriteLine($inputText); $process.StandardInput.Close() }
            if (-not $process.WaitForExit(900000)) {
                try { $process.Kill() } catch {}
                return [pscustomobject]@{ Text = '操作超时，请重试'; Exit = 1 }
            }
            $text = ($process.StandardOutput.ReadToEnd() + $process.StandardError.ReadToEnd()).Trim()
            [pscustomobject]@{ Text = $text; Exit = $process.ExitCode }
        } catch { [pscustomobject]@{ Text = $_.Exception.Message; Exit = 1 } }
    }
    Start-UiOperation $Operation $work @($CORE, $CoreArgs, $Secret)
}
function Apply-ClientOutput([string]$Text) {
    $mode = ''
    foreach ($line in ($Text -split "`r?`n")) { if ($line -match '^client=([a-z-]+)$') { $mode = $Matches[1] } }
    if ($clientModes -notcontains $mode) { $script:currentClient = ''; return $false }
    $script:currentClient = $mode
    $script:suppressClientEvent = $true
    foreach ($item in $win.FindName('ProxyClient').Items) { if ([string]$item.Tag -eq $mode) { $win.FindName('ProxyClient').SelectedItem = $item; break } }
    $script:suppressClientEvent = $false
    return $true
}
function Apply-FlClashPort([string]$Text) {
    $value = ''
    foreach ($line in ($Text -split "`r?`n")) { if ($line -match '^port=(.*)$') { $value = $Matches[1] } }
    if ($value -eq 'auto') { $value = '' }
    $script:savedFlClashPort = if ($value) { $value } else { 'auto' }
    $box = $win.FindName('FlClashPort')
    if (-not $box) { return }
    $script:suppressPortEvent = $true
    $box.Text = $value
    $script:suppressPortEvent = $false
    $script:portLoaded = $true
}
function Apply-StatusOutput([string]$Text) {
    $fields = @{}
    foreach ($token in ($Text -split '\s+')) {
        $pair = $token -split '=', 2
        if ($pair.Count -eq 2) { $fields[$pair[0]] = $pair[1] }
    }
    $current = [string]$fields['current']
    if ($current -notin @('A','B','C','D','none')) { return $false }
    $archived = @()
    if ($fields.ContainsKey('accounts')) {
        if ($fields['accounts'] -ne 'none') {
            $archived = @($fields['accounts'] -split ',')
            if (@($archived | Where-Object { $_ -notin @('A','B','C','D') }).Count) { return $false }
        }
    } else {
        foreach ($slot in @('A','B','C','D')) { if ($fields["has$slot"] -eq '1') { $archived += $slot } }
    }
    $script:currentAccount = $current; $script:archivedAccounts = $archived
    $win.FindName('CurrentAccount').Text = if ($current -eq 'none') { '未初始化' } else { $current }
    foreach ($slot in @('A','B','C','D')) {
        $subtitle = if ($current -eq $slot) { '当前' } elseif ($archived -notcontains $slot) { '未初始化' }
            elseif ($fields["acc$slot"] -match '^([^@]+)@(\d{4})-(\d{2})-(\d{2})$') { "已建档 · $($Matches[1]) · $($Matches[3])-$($Matches[4])" }
            else { '已建档' }
        $win.FindName("Account${slot}Subtitle").Text = $subtitle
        $win.FindName("Btn$slot").Background = if ($current -eq $slot) { '#FF2563EB' } else { '#FF131E31' }
    }
    return $true
}
function Apply-CheckOutput([string]$Text, [int]$ExitCode) {
    $rows.Clear(); foreach ($name in $checkNames) { $rows.Add([pscustomobject]@{ Name = $name; Detail = ''; StateText = '等待'; Color = '#FF6B7280' }) }
    $matched = New-Object 'System.Collections.Generic.HashSet[int]'
    $valid = $ExitCode -eq 0; $hasWarn = $false; $hasSkip = $false
    foreach ($line in ($Text -split "`r?`n")) {
        $kv = $line -split '=', 2
        if ($kv.Count -ne 2) { continue }
        $state = $kv[1] -split ':', 2
        for ($i = 0; $i -lt $rows.Count; $i++) {
            if ($rows[$i].Name -ne $kv[0]) { continue }
            if (-not $matched.Add($i)) { $valid = $false; break }
            $detail = if ($state.Count -gt 1) { $state[1] } else { '' }
            switch ($state[0]) {
                'ok' { $rows[$i] = [pscustomobject]@{ Name = $rows[$i].Name; Detail = $detail; StateText = '通过'; Color = '#FF22C55E' } }
                'warn' { $hasWarn = $true; $rows[$i] = [pscustomobject]@{ Name = $rows[$i].Name; Detail = $detail; StateText = '警告'; Color = '#FFFACC15' } }
                'skip' { $hasSkip = $true; $rows[$i] = [pscustomobject]@{ Name = $rows[$i].Name; Detail = $detail; StateText = '跳过'; Color = '#FF6B7280' } }
                default { $valid = $false; $rows[$i] = [pscustomobject]@{ Name = $rows[$i].Name; Detail = $detail; StateText = '失败'; Color = '#FFF87171' } }
            }
            break
        }
    }
    if ($matched.Count -ne $checkNames.Count) { $valid = $false }
    $script:environmentReady = $valid
    if (-not $valid) {
        Set-Status '检查未过' ([System.Windows.Media.Color]::FromRgb(0xF8,0x71,0x71))
        Set-Banner $(if ($matched.Count -ne $checkNames.Count) { "检测输出不完整($($matched.Count)/$($checkNames.Count))，请重新检查" } else { '存在未通过项，可一键修复或手动处理后重试' }) 'error'
    } else {
        $script:environmentReady = $true
        $label = if ($hasWarn) { '有警告' } elseif ($hasSkip) { '通过（含跳过）' } else { '环境安全' }
        Set-Status $label ([System.Windows.Media.Color]::FromRgb(0x22,0xC5,0x5E))
        Set-Banner $(if ($hasWarn) { '环境可启动，但有警告项需要留意' } elseif ($hasSkip) { '硬性安全项已通过；灰色跳过不表示检查通过' } else { '全部环境检查已完成，可以选择账号启动' }) $(if ($hasWarn) { 'warn' } else { 'success' })
    }
    Set-Busy $false
    return $valid
}
function Refresh-Checks {
    if ($script:isBusy) { return }
    if (-not (Test-Path -LiteralPath $CORE -PathType Leaf)) {
        $script:environmentReady = $false
        $rows.Clear(); foreach ($name in $checkNames) { $rows.Add([pscustomobject]@{ Name = $name; Detail = '核心脚本未安装'; StateText = '失败'; Color = '#FFF87171' }) }
        Set-Status '未安装' ([System.Windows.Media.Color]::FromRgb(0xF8,0x71,0x71)); Set-Banner '未找到核心脚本，请先运行 Windows 安装器' 'error'; Set-Busy $false; return
    }
    Set-Status '检查中' ([System.Windows.Media.Color]::FromRgb(0xFB,0x92,0x3C)); Set-Banner '正在执行完整环境检查…' 'info'
    $work = {
        param($core, $base)
        & powershell -NoProfile -ExecutionPolicy Bypass -File $core checkdetail 2>$null | Out-Null
        $checkExit = $LASTEXITCODE
        $checks = if (Test-Path "$base\last-check.txt") { (Get-Content "$base\last-check.txt" -Encoding UTF8) -join "`n" } else { '' }
        $status = (& powershell -NoProfile -ExecutionPolicy Bypass -File $core status 2>$null | Out-String).Trim(); $statusExit = $LASTEXITCODE
        $client = (& powershell -NoProfile -ExecutionPolicy Bypass -File $core get-client 2>$null | Out-String).Trim(); $clientExit = $LASTEXITCODE
        $port = (& powershell -NoProfile -ExecutionPolicy Bypass -File $core get-flclash-controller 2>$null | Out-String).Trim()
        [pscustomobject]@{ Checks = $checks; CheckExit = $checkExit; Status = $status; StatusExit = $statusExit; Client = $client; ClientExit = $clientExit; Port = $port }
    }
    Start-UiOperation 'refresh' $work @($CORE,$BASE)
}
function Switch-To($target) {
    if ($script:isBusy -or $target -notin @('A','B','C','D')) { return }
    if (-not $script:environmentReady) { Set-Banner '上次检查未通过，切换前必须重新完成审计' 'warn' } else { Set-Banner "正在执行账号 $target 的切换前审计…" 'info' }
    $script:pendingSwitch = $target
    Refresh-Checks
}
function Complete-UiOperation([string]$Operation, $Result) {
    if ($Operation -eq 'refresh') {
        if (-not $Result) { $script:pendingSwitch = ''; $script:environmentReady = $false; Set-Status '检查失败' ([System.Windows.Media.Color]::FromRgb(0xF8,0x71,0x71)); Set-Banner '核心脚本没有返回检查结果' 'error'; Set-Busy $false; return }
        $statusOk = $Result.StatusExit -eq 0 -and (Apply-StatusOutput $Result.Status)
        $clientOk = $Result.ClientExit -eq 0 -and (Apply-ClientOutput $Result.Client)
        if ($Result.Port) { Apply-FlClashPort $Result.Port }
        $checksOk = Apply-CheckOutput $Result.Checks $Result.CheckExit
        $script:environmentReady = $checksOk -and $statusOk -and $clientOk
        if (-not $statusOk -or -not $clientOk) { $script:environmentReady = $false; Set-Status '状态异常' ([System.Windows.Media.Color]::FromRgb(0xF8,0x71,0x71)); Set-Banner '无法读取账号或代理客户端状态，请更新核心脚本后重试' 'error' }
        Set-Busy $false
        if ($script:environmentReady -and $script:pendingSwitch) {
            $next = [string]$script:pendingSwitch
            $script:pendingSwitch = ''
            Set-Status '切换中' ([System.Windows.Media.Color]::FromRgb(0x60,0xA5,0xFA)); Set-Banner "正在切换到账号 $next…" 'info'
            Start-CommandOperation 'switch' @('switch',$next)
        } else {
            $script:pendingSwitch = ''
        }
        return
    }
    $text = if ($Result -and $Result.Text) { [string]$Result.Text } else { '' }
    $exit = if ($Result -and $null -ne $Result.Exit) { [int]$Result.Exit } else { 1 }
    if ($Operation -eq 'fix') {
        $line = $text -split "`r?`n" | Where-Object { $_ -match '^FIX:.*(FAIL|✗|无法|未恢复|未完全|未找到|模式|规则|TUN)' } | Select-Object -Last 1
        Set-Banner $(if ($line) { $line.Trim() } elseif ($text) { $text } else { '修复流程结束' }) $(if ($exit -eq 0 -and $text -notmatch 'FAIL|✗') { 'info' } else { 'error' }); Refresh-Checks; return
    }
    if ($Operation -eq 'switch') {
        if ($exit -eq 0 -and $text -match '(?m)^(OK|INFO):' -and $text -notmatch '(?m)^FAIL:') { Set-Banner '账号切换完成，Claude 启动中' 'success' }
        else { Set-Banner $(if ($text) { $text } else { '切换未返回成功结果，请重试' }) 'error' }
        Refresh-Checks; return
    }
    if ($Operation -in @('set-client','set-region','set-flclash-controller','set-bound-ip')) {
        if ($exit -eq 0 -and $text -match '(?m)^OK:') { Set-Banner ($text -split "`r?`n" | Select-Object -Last 1) 'success' }
        else { Set-Banner $(if ($text) { $text } else { '操作失败，请重试' }) 'error' }
        Refresh-Checks; return
    }
    if ($Operation -like 'tool:*') {
        if ($script:activeToolOutput) { $script:activeToolOutput.Text = if ($text) { $text } else { '没有返回内容' }
            $script:activeToolOutput.ScrollToEnd() }
        Set-Busy $false; return
    }
    if ($Operation -eq 'open-safe') { Set-Banner $(if ($text) { $text } else { '操作完成' }) $(if ($exit -eq 0) { 'success' } else { 'error' }); return }
    if ($Operation -in @('snapshot-export','snapshot-import')) {
        [void][System.Windows.MessageBox]::Show($(if ($text) { $text } else { '操作失败' }), $(if ($exit -eq 0) { '快照操作完成' } else { '快照操作失败' }))
        Refresh-Checks
    }
}
function Show-TextTool([string]$Command) {
    if ($script:isBusy) { return }
    if ($script:activeToolOutput) { $script:activeToolOutput.Text = "正在执行 $Command…" }
    Start-CommandOperation "tool:$Command" @($Command)
}
function Show-ToolsWindow {
    if ($script:isBusy) { return }
    $toolsXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="维护工具" Width="620" Height="700" MinWidth="500" MinHeight="520" ResizeMode="CanResize" WindowStartupLocation="CenterOwner" Background="#FF12141D" Foreground="White" FontFamily="Segoe UI">
    <Grid Margin="22"><Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
        <StackPanel Grid.Row="0" Margin="0,0,0,16"><TextBlock Text="维护工具" FontSize="21" FontWeight="Bold"/><TextBlock Text="只读体检、隔离打开与加密快照迁移" FontSize="11" Foreground="#B3FFFFFF" Margin="0,4,0,0"/></StackPanel>
        <UniformGrid Grid.Row="1" Columns="2">
            <Button x:Name="BtnFingerprint" Content="设备指纹体检" Margin="0,0,6,8" Padding="12,9"/><Button x:Name="BtnCliInfo" Content="Claude Code CLI 体检" Margin="6,0,0,8" Padding="12,9"/>
            <Button x:Name="BtnOpenSafe" Content="安全打开链接…" Margin="0,0,6,8" Padding="12,9"/><Button x:Name="BtnRegion" Content="重新适配出口地区" Margin="6,0,0,8" Padding="12,9"/>
            <Button x:Name="BtnSnapshotExport" Content="导出加密快照…" Margin="0,0,6,8" Padding="12,9"/><Button x:Name="BtnSnapshotImport" Content="导入加密快照…" Margin="6,0,0,8" Padding="12,9"/>
<Button x:Name="BtnBoundIp" Content="账号绑定出口 IP…" Margin="0,0,6,8" Padding="12,9"/>
        </UniformGrid>
        <Border Grid.Row="2" CornerRadius="10" Background="#0DFFFFFF" BorderBrush="#1FFFFFFF" BorderThickness="1" Padding="10" Margin="0,8,0,0">
            <TextBox x:Name="ToolOutput" Text="选择上方工具；体检结果只显示在本机。" FontFamily="Consolas" FontSize="12" Foreground="#E6FFFFFF" Background="Transparent" BorderThickness="0" IsReadOnly="True" TextWrapping="Wrap" AcceptsReturn="True" VerticalScrollBarVisibility="Auto"/>
        </Border>
        <Button x:Name="BtnCloseTools" Grid.Row="3" Content="关闭" HorizontalAlignment="Right" Margin="0,14,0,0" Padding="16,7"/>
    </Grid>
</Window>
"@
    $toolReader = New-Object System.Xml.XmlNodeReader ([xml]$toolsXaml)
    $toolWin = [Windows.Markup.XamlReader]::Load($toolReader); $toolWin.Owner = $win
    $script:activeToolOutput = $toolWin.FindName('ToolOutput')
    $toolWin.FindName('BtnFingerprint').Add_Click({ Show-TextTool 'fingerprint' })
    $toolWin.FindName('BtnCliInfo').Add_Click({ Show-TextTool 'cli-info' })
    $toolWin.FindName('BtnOpenSafe').Add_Click({ Show-OpenSafeDialog $toolWin })
    $toolWin.FindName('BtnRegion').Add_Click({ if (-not $script:isBusy) { $toolWin.Close(); Set-Banner '正在重新适配出口地区，可能需要管理员授权…' 'info'; Start-CommandOperation 'set-region' @('set-region') } })
    $toolWin.FindName('BtnSnapshotExport').Add_Click({ Show-SnapshotDialog 'export' $toolWin })
    $toolWin.FindName('BtnSnapshotImport').Add_Click({ Show-SnapshotDialog 'import' $toolWin })
    $toolWin.FindName('BtnBoundIp').Add_Click({ Show-BoundIpDialog $toolWin })
    $toolWin.FindName('BtnCloseTools').Add_Click({ $toolWin.Close() })
    $toolWin.Add_Closed({ $script:activeToolOutput = $null })
    [void]$toolWin.ShowDialog()
}
function Show-BoundIpDialog($Owner) {
    if ($script:isBusy) { return }
    # 账号绑定出口 IP 硬闸的设置入口:读当前绑定值(只读命令,同步执行)。
    $boundText = Invoke-Core @('get-bound-ip')
    $boundNow = ''
    if ($script:lastCoreExit -eq 0 -and $boundText -match '(?m)^bound=(\S*)$') { $boundNow = $Matches[1] }
    $inputXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="账号绑定出口 IP" Width="560" Height="360" ResizeMode="NoResize" WindowStartupLocation="CenterOwner" Background="#FF12141D" Foreground="White">
    <StackPanel Margin="22">
        <TextBlock Text="账号绑定出口 IP" FontSize="18" FontWeight="Bold"/>
        <TextBlock x:Name="BoundCurrent" FontSize="12" Foreground="#B3FFFFFF" Margin="0,6,0,2"/>
        <TextBlock Text="绑定后当前安装的「出口IP」硬性检查将同时要求匹配目标国家且精确等于此 IP(同国家换线漂移也会拦截;A–D 共用此全局绑定,换专线时请同步更新)。点「清除绑定」可退回仅按国家判定。" FontSize="11" Foreground="#B3FFFFFF" TextWrapping="Wrap" Margin="0,4,0,12"/>
        <TextBlock Text="手动绑定 IP(公网单播 IPv4,不含前导零)" FontSize="11"/>
        <TextBox x:Name="BoundIpInput" MinHeight="34" Margin="0,6,0,0" ToolTip="例如 203.0.113.10;内网/回环/198.18 Fake-IP 地址会被拒绝"/>
        <TextBlock x:Name="BoundError" Foreground="#FFF87171" FontSize="11" TextWrapping="Wrap" Margin="0,8,0,0"/>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
            <Button x:Name="BtnBoundClear" Content="清除绑定" Padding="14,7" Margin="0,0,8,0"/>
            <Button x:Name="BtnBoundAuto" Content="探测并绑定当前出口" Padding="14,7" Margin="0,0,8,0"/>
            <Button x:Name="BtnBoundSave" Content="保存绑定" Padding="14,7" Background="#FF6366F1"/>
        </StackPanel>
    </StackPanel>
</Window>
"@
    $inputReader = New-Object System.Xml.XmlNodeReader ([xml]$inputXaml); $inputWin = [Windows.Markup.XamlReader]::Load($inputReader); $inputWin.Owner = $Owner
    $inputWin.FindName('BoundCurrent').Text = if ($boundNow) { "当前绑定:$boundNow(出口必须恒等于此 IP)" } else { '当前绑定:未绑定(按国家判定)' }
    if ($boundNow) { $inputWin.FindName('BoundIpInput').Text = $boundNow }
    $startSet = {
        param([string]$value)
        $inputWin.Close()
        Set-Banner $(if ($value -eq 'auto') { '正在探测当前出口并绑定…' } elseif ($value -eq 'clear') { '正在清除出口 IP 绑定…' } else { "正在绑定出口 IP $value…" }) 'info'
        Start-CommandOperation 'set-bound-ip' @('set-bound-ip', $value)
    }
    $inputWin.FindName('BtnBoundSave').Add_Click({
        $ip = $inputWin.FindName('BoundIpInput').Text.Trim()
        if (-not $ip) { $inputWin.FindName('BoundError').Text = '请输入要绑定的公网 IPv4，或点「清除绑定」'; return }
        if ($ip -notmatch '^(\d{1,3}\.){3}\d{1,3}$') { $inputWin.FindName('BoundError').Text = '请输入合法公网 IPv4(不含前导零)'; return }
        & $startSet $ip
    })
    $inputWin.FindName('BtnBoundAuto').Add_Click({ & $startSet 'auto' })
    $inputWin.FindName('BtnBoundClear').Add_Click({ & $startSet 'clear' })
    [void]$inputWin.ShowDialog()
}
function Show-OpenSafeDialog($Owner) {
    if ($script:isBusy) { return }
    $inputXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="安全打开链接" Width="520" Height="230" ResizeMode="NoResize" WindowStartupLocation="CenterOwner" Background="#FF12141D" Foreground="White">
    <StackPanel Margin="22"><TextBlock Text="在一次性隔离浏览器中打开" FontSize="18" FontWeight="Bold"/><TextBlock Text="仅支持 http/https；会话会随窗口关闭销毁" FontSize="11" Foreground="#B3FFFFFF" Margin="0,5,0,14"/>
        <TextBox x:Name="SafeUrl" ToolTip="输入完整 http/https 链接"/>
        <TextBlock x:Name="SafeError" Foreground="#FFF87171" FontSize="11" TextWrapping="Wrap" Margin="0,8,0,0"/>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0"><Button x:Name="BtnCancelSafe" Content="取消" Padding="14,7" Margin="0,0,8,0"/><Button x:Name="BtnConfirmSafe" Content="隔离打开" Padding="14,7" Background="#FF6366F1"/></StackPanel>
    </StackPanel>
</Window>
"@
    $inputReader = New-Object System.Xml.XmlNodeReader ([xml]$inputXaml); $inputWin = [Windows.Markup.XamlReader]::Load($inputReader); $inputWin.Owner = $Owner
    $inputWin.FindName('BtnCancelSafe').Add_Click({ $inputWin.Close() })
    $inputWin.FindName('BtnConfirmSafe').Add_Click({
        $url = $inputWin.FindName('SafeUrl').Text.Trim()
        if ($url -notmatch '^https?://\S+$') { $inputWin.FindName('SafeError').Text = '请输入完整 http/https 链接'; return }
        $inputWin.Close(); $Owner.Close(); Set-Banner '正在启动一次性隔离浏览器…' 'info'; Start-CommandOperation 'open-safe' @('open-safe',$url)
    })
    [void]$inputWin.ShowDialog()
}
function Show-SnapshotDialog([string]$Kind, $Owner) {
    if ($script:isBusy) { return }
    $slots = if ($Kind -eq 'export') { @($script:archivedAccounts | Where-Object { $_ -ne $script:currentAccount }) } else { @('A','B','C','D' | Where-Object { $script:archivedAccounts -notcontains $_ }) }
    if (-not $slots.Count) { [void][System.Windows.MessageBox]::Show($(if ($Kind -eq 'export') { '没有可导出的已归档账号，请先切换一次完成归档' } else { '没有空账号槽位可导入' }), '快照迁移'); return }
    $dialogXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="加密快照迁移" Width="500" Height="420" ResizeMode="NoResize" WindowStartupLocation="CenterOwner" Background="#FF12141D" Foreground="White">
    <Window.Resources>
        $comboBoxStyles
    </Window.Resources>
    <StackPanel Margin="22"><TextBlock x:Name="SnapshotTitle" FontSize="19" FontWeight="Bold"/><TextBlock Text="Windows .csnap 格式；密码无法找回，不与 macOS DMG 兼容" FontSize="11" Foreground="#B3FFFFFF" TextWrapping="Wrap" Margin="0,5,0,14"/>
        <TextBlock Text="账号槽位" FontSize="11"/><ComboBox x:Name="SnapshotSlot" MinHeight="34" Margin="0,4,0,10"/>
        <TextBlock Text="快照文件" FontSize="11"/><Grid Margin="0,4,0,10"><Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions><TextBox x:Name="SnapshotPath" IsReadOnly="True"/><Button x:Name="BtnSnapshotBrowse" Grid.Column="1" Content="浏览…" Padding="12,7" Margin="8,0,0,0"/></Grid>
        <TextBlock Text="密码（至少 8 位）" FontSize="11"/><PasswordBox x:Name="SnapshotPassword" Margin="0,4,0,10"/>
        <StackPanel x:Name="SnapshotConfirmPanel"><TextBlock Text="再次输入密码" FontSize="11"/><PasswordBox x:Name="SnapshotConfirm" Margin="0,4,0,0"/></StackPanel>
        <TextBlock x:Name="SnapshotError" Foreground="#FFF87171" FontSize="11" TextWrapping="Wrap" Margin="0,8,0,0"/>
        <Button x:Name="BtnSnapshotSubmit" Content="开始" HorizontalAlignment="Right" Padding="16,8" Background="#FF6366F1" Margin="0,12,0,0"/>
    </StackPanel>
</Window>
"@
    $dialogReader = New-Object System.Xml.XmlNodeReader ([xml]$dialogXaml); $dialogWin = [Windows.Markup.XamlReader]::Load($dialogReader); $dialogWin.Owner = $Owner
    $dialogWin.FindName('SnapshotTitle').Text = if ($Kind -eq 'export') { '导出加密快照' } else { '导入加密快照' }
    if ($Kind -eq 'import') { $dialogWin.FindName('SnapshotConfirmPanel').Visibility = 'Collapsed'; $dialogWin.Height = 360 }
    foreach ($slot in $slots) { [void]$dialogWin.FindName('SnapshotSlot').Items.Add($slot) }
    $dialogWin.FindName('SnapshotSlot').SelectedIndex = 0
    $dialogWin.FindName('BtnSnapshotBrowse').Add_Click({
        if ($Kind -eq 'export') {
            $dialog = New-Object Microsoft.Win32.SaveFileDialog; $dialog.FileName = "account-$($dialogWin.FindName('SnapshotSlot').SelectedItem).csnap"; $dialog.Filter = 'Claude 加密快照|*.csnap'; $dialog.DefaultExt = '.csnap'; $dialog.AddExtension = $true
        } else {
            $dialog = New-Object Microsoft.Win32.OpenFileDialog; $dialog.Filter = 'Claude 加密快照|*.csnap'
        }
        if ($dialog.ShowDialog() -eq $true) { $dialogWin.FindName('SnapshotPath').Text = $dialog.FileName }
    })
    $dialogWin.FindName('BtnSnapshotSubmit').Add_Click({
        $slot = [string]$dialogWin.FindName('SnapshotSlot').SelectedItem; $path = $dialogWin.FindName('SnapshotPath').Text.Trim()
        $password = $dialogWin.FindName('SnapshotPassword').Password
        if (-not $path -or $password.Length -lt 8) { $dialogWin.FindName('SnapshotError').Text = '请选择文件并输入至少 8 位密码'; return }
        if ($Kind -eq 'export' -and $password -cne $dialogWin.FindName('SnapshotConfirm').Password) { $dialogWin.FindName('SnapshotError').Text = '两次密码不一致'; return }
        $args = if ($Kind -eq 'export') { @('snapshot-export',$slot,$path,'--password-stdin') } else { @('snapshot-import',$path,$slot,'--password-stdin') }
        $dialogWin.Close(); $Owner.Close(); Set-Banner '正在校验并处理加密快照…' 'info'; Start-CommandOperation "snapshot-$Kind" $args $password
    })
    [void]$dialogWin.ShowDialog()
}
function Show-CheckSettings {
    $configJson = Invoke-Core @('get-check-config')
    if ($script:lastCoreExit -ne 0 -or [string]::IsNullOrWhiteSpace($configJson)) { [void][System.Windows.MessageBox]::Show('无法读取检查设置，请确认核心脚本已更新。', '检查设置'); return }
    try { $config = $configJson | ConvertFrom-Json -ErrorAction Stop } catch { [void][System.Windows.MessageBox]::Show('检查设置格式无效，请恢复默认设置。', '检查设置'); return }
    $settingsXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="检查设置" Width="540" Height="650" MinWidth="480" MinHeight="520" ResizeMode="CanResize" WindowStartupLocation="CenterOwner" Background="#FF12141D" Foreground="White">
    <Grid Margin="22"><Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
        <StackPanel Grid.Row="0" Margin="0,0,0,14"><TextBlock Text="检查设置" FontSize="20" FontWeight="Bold"/><TextBlock Text="硬性安全项始终执行；跳过不等于通过" FontSize="11" Foreground="#B3FFFFFF" Margin="0,4,0,0"/></StackPanel>
        <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto"><StackPanel>
            <Border CornerRadius="10" Background="#0DFFFFFF" Padding="14" Margin="0,0,0,12"><StackPanel><TextBlock Text="可自定义的非关键检查" FontWeight="Bold" Margin="0,0,0,10"/>
                <CheckBox x:Name="Check_IP" Content="IP 与上次一致" Margin="0,5"/><CheckBox x:Name="Check_DNS" Content="DNS 走隧道" Margin="0,5"/><CheckBox x:Name="Check_WebRTC" Content="WebRTC" Margin="0,5"/>
                <CheckBox x:Name="Check_Locale" Content="客户端语言" Margin="0,5"/><CheckBox x:Name="Check_ASN" Content="ASN 属性" Margin="0,5"/><CheckBox x:Name="Check_Eco" Content="生态可达性" Margin="0,5"/>
                <CheckBox x:Name="Check_Purity" Content="IP 纯净度" Margin="0,5"/><CheckBox x:Name="Check_ProxyFlag" Content="IP 代理标记" Margin="0,5"/><CheckBox x:Name="Check_Datacenter" Content="IP 机房属性" Margin="0,5"/><CheckBox x:Name="Check_Blacklist" Content="IP 黑名单" Margin="0,5"/>
                <TextBlock Text="关闭后会真正跳过探测，并以灰色显示。出口国家、代理/TUN、Kill-Switch、保镖、账号归档和更新校验不可关闭。" FontSize="11" Foreground="#B3FFFFFF" TextWrapping="Wrap" Margin="0,8,0,0"/>
            </StackPanel></Border>
            <Border CornerRadius="10" Background="#0DFFFFFF" Padding="14" Margin="0,0,0,12"><StackPanel><CheckBox x:Name="CheckAllow" Content="将上述非关键项的失败降为警告" Margin="0,5"/><TextBlock Text="只影响以上 10 项，不放宽硬性安全项，也不会自动关闭检测。" FontSize="11" Foreground="#B3FFFFFF" TextWrapping="Wrap" Margin="0,0,0,8"/><CheckBox x:Name="CheckLogging" Content="记录脱敏客户端日志" Margin="0,5"/><TextBlock Text="仅记录版本、命令、退出码、耗时和检查状态，不记录 IP、凭据或账号内容。" FontSize="11" Foreground="#B3FFFFFF" TextWrapping="Wrap"/></StackPanel></Border>
            <Border CornerRadius="10" Background="#0DFFFFFF" Padding="14"><StackPanel><Button x:Name="BtnExportInSettings" Content="导出脱敏诊断日志…" Padding="12,7" HorizontalAlignment="Left"/><TextBlock Text="%USERPROFILE%\.claude-switcher\logs\client.log" FontSize="10" Foreground="#99FFFFFF" Margin="0,8,0,0"/></StackPanel></Border>
        </StackPanel></ScrollViewer>
        <StackPanel Grid.Row="2" Margin="0,14,0,0"><TextBlock x:Name="SettingsMessage" Text="" FontSize="11" Foreground="#FFFACC15" TextWrapping="Wrap" Margin="0,0,0,8"/><StackPanel Orientation="Horizontal"><Button x:Name="BtnDefaults" Content="恢复默认" Padding="12,7"/><Button x:Name="BtnSaveSettings" Content="保存并重新检查" Padding="12,7" Margin="12,0,0,0" FontWeight="Bold" Background="#FF6366F1"/></StackPanel></StackPanel>
    </Grid>
</Window>
"@
    $settingsReader = New-Object System.Xml.XmlNodeReader ([xml]$settingsXaml); $settingsWin = [Windows.Markup.XamlReader]::Load($settingsReader); $settingsWin.Owner = $win
    $map = @(@{ Name = 'IP一致'; Control = 'Check_IP' },@{ Name = 'DNS'; Control = 'Check_DNS' },@{ Name = 'WebRTC'; Control = 'Check_WebRTC' },@{ Name = '客户端语言'; Control = 'Check_Locale' },@{ Name = 'ASN属性'; Control = 'Check_ASN' },@{ Name = '生态可达性'; Control = 'Check_Eco' },@{ Name = 'IP纯净度'; Control = 'Check_Purity' },@{ Name = 'IP代理标记'; Control = 'Check_ProxyFlag' },@{ Name = 'IP机房属性'; Control = 'Check_Datacenter' },@{ Name = 'IP黑名单'; Control = 'Check_Blacklist' })
    $disabled = @($config.disabled); foreach ($item in $map) { $settingsWin.FindName($item.Control).IsChecked = ($disabled -notcontains $item.Name) }
    $settingsWin.FindName('CheckAllow').IsChecked = [bool]$config.allowOptionalFailures; $settingsWin.FindName('CheckLogging').IsChecked = [bool]$config.logging
    $settingsWin.FindName('BtnDefaults').Add_Click({ foreach ($item in $map) { $settingsWin.FindName($item.Control).IsChecked = $true }; $settingsWin.FindName('CheckAllow').IsChecked = $false; $settingsWin.FindName('CheckLogging').IsChecked = $true; $settingsWin.FindName('SettingsMessage').Text = '已恢复默认选项，点击保存后生效' })
    $settingsWin.FindName('BtnSaveSettings').Add_Click({
        $newDisabled = @(); foreach ($item in $map) { if ($settingsWin.FindName($item.Control).IsChecked -ne $true) { $newDisabled += $item.Name } }
        # 信誉接口配置不在这个界面里编辑,但保存时必须带回 url/threshold/cacheDays ——
        # 省略 key 字段,由核心脚本在 url 未变时保留既有密钥(get-check-config 不会回显密钥)。
        $newConfig = [pscustomobject]@{ disabled = @($newDisabled); allowOptionalFailures = [bool]$settingsWin.FindName('CheckAllow').IsChecked; logging = [bool]$settingsWin.FindName('CheckLogging').IsChecked }
        if ($null -ne $config.ipReputation) {
            $newConfig | Add-Member -NotePropertyName ipReputation -NotePropertyValue ([pscustomobject]@{
                url = [string]$config.ipReputation.url
                threshold = [double]$config.ipReputation.threshold
                cacheDays = [int]$config.ipReputation.cacheDays
            })
        }
        $saveResult = Invoke-Core @('set-check-config', ($newConfig | ConvertTo-Json -Depth 4 -Compress))
        if ($script:lastCoreExit -ne 0 -or $saveResult -notmatch '(?m)^OK:') { $settingsWin.FindName('SettingsMessage').Text = '保存失败，请检查配置后重试'; return }
        $settingsWin.FindName('SettingsMessage').Text = '设置已保存，正在重新检查'; Refresh-Checks
    })
    $settingsWin.FindName('BtnExportInSettings').Add_Click({ Export-DiagnosticLog }); [void]$settingsWin.ShowDialog()
}
function Export-DiagnosticLog {
    $dialog = New-Object Microsoft.Win32.SaveFileDialog; $dialog.Title = '导出脱敏诊断日志'; $dialog.FileName = 'claude-switcher-diagnostics.zip'; $dialog.DefaultExt = '.zip'; $dialog.Filter = 'ZIP 压缩包|*.zip'; $dialog.AddExtension = $true
    if ($dialog.ShowDialog() -ne $true) { return }
    $result = Invoke-Core @('export-diagnostics', $dialog.FileName)
    if ($script:lastCoreExit -eq 0 -and $result -match '(?m)^OK:') { [void][System.Windows.MessageBox]::Show($result, '诊断日志已导出') } else { [void][System.Windows.MessageBox]::Show('诊断日志导出失败，请重试。', '导出失败') }
}

$script:checkJob = $null; $script:checkTimer = $null; $script:checkManual = $false
$script:updateJob = $null; $script:updateTimer = $null; $script:updateRunning = $false; $script:latestVersion = ''
function Get-UiVersion {
    $vf = Join-Path $BASE 'version.txt'
    if (Test-Path -LiteralPath $vf) { try { $v = ([string](Get-Content -LiteralPath $vf -Raw -Encoding UTF8 -ErrorAction Stop)).Trim(); if ($v) { return $v } } catch {} }
    return 'unknown'
}
function ConvertFrom-UpdateOutput([string]$text) { $map = @{}; foreach ($line in ($text -split "`r?`n")) { $kv = $line -split '=', 2; if ($kv.Count -eq 2) { $map[$kv[0].Trim()] = $kv[1].Trim() } }; return $map }
function Write-UpdateCache([string]$status, [string]$latest) { try { $obj = [pscustomobject]@{ checkedAt = (Get-Date).ToString('o'); latest = $latest; status = $status }; [IO.File]::WriteAllText((Join-Path $BASE 'update-check.json'), ($obj | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding($false))) } catch {} }
function Read-UpdateCache { $p = Join-Path $BASE 'update-check.json'; if (-not (Test-Path -LiteralPath $p)) { return $null }; try { return (Get-Content -LiteralPath $p -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json) } catch { return $null } }
function Test-UpdateCacheFresh($cache) { if (-not $cache -or -not $cache.checkedAt) { return $false }; try { $hours = ((Get-Date) - [DateTime]::Parse([string]$cache.checkedAt, [Globalization.CultureInfo]::InvariantCulture)).TotalHours; return ($hours -ge 0 -and $hours -lt 24) } catch { return $false } }
function Set-UpdateText([string]$text, [string]$hex) { $win.FindName('UpdateText').Text = $text; $win.FindName('UpdateText').Foreground = (New-Object System.Windows.Media.BrushConverter).ConvertFromString($hex) }
function Show-UpdateAvailable([string]$latest) { $script:latestVersion = $latest; Set-UpdateText "发现新版本 v$latest（当前 v$(Get-UiVersion)）" '#FFE0E7FF'; $win.FindName('BtnUpdate').Visibility = 'Visible'; $win.FindName('BtnUpdate').IsEnabled = -not $script:isBusy; $win.FindName('BtnLater').Content = '稍后'; $win.FindName('BtnLater').Visibility = 'Visible'; $win.FindName('UpdateBar').Visibility = 'Visible' }
function Show-UpdateNote([string]$text, [bool]$isError) { $script:latestVersion = ''; Set-UpdateText $text $(if ($isError) { '#FFF87171' } else { '#FFE0E7FF' }); $win.FindName('BtnUpdate').Visibility = 'Collapsed'; $win.FindName('BtnLater').Content = '关闭'; $win.FindName('BtnLater').Visibility = 'Visible'; $win.FindName('UpdateBar').Visibility = 'Visible' }
function Show-UpdateChecking { Set-UpdateText '正在检查更新…' '#FFE0E7FF'; $win.FindName('BtnUpdate').Visibility = 'Collapsed'; $win.FindName('BtnLater').Content = '关闭'; $win.FindName('BtnLater').Visibility = 'Visible'; $win.FindName('UpdateBar').Visibility = 'Visible' }
function Start-UpdateCheck([bool]$manual) {
    if ($script:updateRunning) { return }
    if ($script:checkJob) { if ($script:checkJob.State -in @('Running','NotStarted')) { if ($manual) { $script:checkManual = $true; Show-UpdateChecking }; return }; Remove-Job $script:checkJob -Force -ErrorAction SilentlyContinue; $script:checkJob = $null }
    if (-not $manual) { $cache = Read-UpdateCache; if (Test-UpdateCacheFresh $cache) { if ($cache.status -eq 'update_available' -and $cache.latest) { Show-UpdateAvailable ([string]$cache.latest); return }; if ($cache.status -eq 'dismissed') { return } } }
    if ($script:checkTimer) { $script:checkTimer.Stop(); $script:checkTimer = $null }
    $script:checkManual = $manual; if ($manual) { Show-UpdateChecking }
    try { $script:checkJob = Start-Job -ScriptBlock { param($core) try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}; & powershell -NoProfile -ExecutionPolicy Bypass -File $core check-update 2>$null } -ArgumentList $CORE } catch { $script:checkJob = $null; if ($manual) { Show-UpdateNote ("检查更新失败：" + $_.Exception.Message) $true }; return }
    $script:checkTimer = New-Object System.Windows.Threading.DispatcherTimer; $script:checkTimer.Interval = [TimeSpan]::FromMilliseconds(500)
    $script:checkTimer.Add_Tick({
        if (-not $script:checkJob) { $script:checkTimer.Stop(); return }
        if ($script:checkJob.State -notin @('Completed','Failed','Stopped')) { return }
        $script:checkTimer.Stop(); $out = (Receive-Job $script:checkJob -ErrorAction SilentlyContinue | Out-String); Remove-Job $script:checkJob -Force -ErrorAction SilentlyContinue; $script:checkJob = $null
        $kv = ConvertFrom-UpdateOutput $out; $manualNow = [bool]$script:checkManual
        if ($kv['STATUS'] -eq 'update_available' -and $kv['LATEST']) { Show-UpdateAvailable ([string]$kv['LATEST']); Write-UpdateCache 'update_available' ([string]$kv['LATEST']) }
        elseif ($manualNow) { if ($kv['STATUS'] -eq 'latest') { Show-UpdateNote ("已是最新版本 v" + $kv['LATEST']) $false; Write-UpdateCache 'latest' ([string]$kv['LATEST']) } else { Show-UpdateNote ("检查更新失败：" + $(if ($kv['MESSAGE']) { $kv['MESSAGE'] } else { '无法获取更新信息' })) $true } }
        elseif ($kv['STATUS'] -eq 'latest') { Write-UpdateCache 'latest' ([string]$kv['LATEST']) }
    }); $script:checkTimer.Start()
}

$win.FindName('BtnRefresh').Add_Click({ Refresh-Checks })
$win.FindName('BtnFix').Add_Click({ if (-not $script:isBusy) { Set-Status '修复中' ([System.Windows.Media.Color]::FromRgb(0xFB,0x92,0x3C)); Set-Banner '正在修复…（可能弹出管理员授权框）' 'info'; Start-CommandOperation 'fix' @('fix') } })
foreach ($slot in @('A','B','C','D')) { $win.FindName("Btn$slot").Add_Click({ Switch-To $slot }.GetNewClosure()) }
$win.FindName('ProxyClient').Add_SelectionChanged({ if ($script:suppressClientEvent -or $script:isBusy) { return }; $selected = $win.FindName('ProxyClient').SelectedItem; if (-not $selected) { return }; $mode = [string]$selected.Tag; if ($clientModes -contains $mode -and $mode -ne $script:currentClient) { Set-Banner "正在切换代理客户端为 $mode…" 'info'; Start-CommandOperation 'set-client' @('set-client',$mode) } })
$win.FindName('FlClashPort').Add_LostFocus({ if ($script:suppressPortEvent -or $script:isBusy -or -not $script:portLoaded) { return }; $raw = ([string]$win.FindName('FlClashPort').Text).Trim(); if (-not $raw) { $raw = 'auto' }; if ($raw -eq $script:savedFlClashPort) { return }; Start-CommandOperation 'set-flclash-controller' @('set-flclash-controller',$raw) })
$win.FindName('BtnTools').Add_Click({ Show-ToolsWindow }); $win.FindName('BtnSettings').Add_Click({ Show-CheckSettings }); $win.FindName('BtnDiagnostics').Add_Click({ Export-DiagnosticLog })
$win.FindName('BtnCheckUpdate').Add_Click({ if ($script:updateRunning -or $script:isBusy) { return }; Remove-Item -LiteralPath (Join-Path $BASE 'update-check.json') -Force -ErrorAction SilentlyContinue; Start-UpdateCheck $true })
$win.FindName('BtnLater').Add_Click({ if ($script:checkJob) { Stop-Job $script:checkJob -ErrorAction SilentlyContinue; Remove-Job $script:checkJob -Force -ErrorAction SilentlyContinue; $script:checkJob = $null }; if ($script:checkTimer) { $script:checkTimer.Stop() }; $win.FindName('UpdateBar').Visibility = 'Collapsed'; Write-UpdateCache 'dismissed' $(if ($script:latestVersion) { [string]$script:latestVersion } else { '' }) })
$win.FindName('BtnUpdate').Add_Click({
    if ($script:updateRunning -or $script:isBusy) { return }
    $script:updateRunning = $true; $win.FindName('BtnUpdate').IsEnabled = $false; $win.FindName('BtnLater').IsEnabled = $false; $win.FindName('BtnCheckUpdate').IsEnabled = $false
    if ($script:updateTimer) { $script:updateTimer.Stop(); $script:updateTimer = $null }; Set-UpdateText '正在下载并校验…' '#FFE0E7FF'
    try { $script:updateJob = Start-Job -ScriptBlock { param($core) try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}; & powershell -NoProfile -ExecutionPolicy Bypass -File $core update-now 2>$null } -ArgumentList $CORE } catch { $script:updateRunning = $false; $win.FindName('BtnUpdate').IsEnabled = $true; $win.FindName('BtnLater').IsEnabled = $true; $win.FindName('BtnCheckUpdate').IsEnabled = $true; Set-UpdateText ("更新失败：" + $_.Exception.Message) '#FFF87171'; return }
    $script:updateTimer = New-Object System.Windows.Threading.DispatcherTimer; $script:updateTimer.Interval = [TimeSpan]::FromMilliseconds(500)
    $script:updateTimer.Add_Tick({
        if (-not $script:updateJob) { $script:updateTimer.Stop(); return }; if ($script:updateJob.State -notin @('Completed','Failed','Stopped')) { return }
        $script:updateTimer.Stop(); $out = (Receive-Job $script:updateJob -ErrorAction SilentlyContinue | Out-String); Remove-Job $script:updateJob -Force -ErrorAction SilentlyContinue; $script:updateJob = $null; $script:updateRunning = $false
        $kv = ConvertFrom-UpdateOutput $out
        if ($kv['STATUS'] -eq 'updated') {
            Set-UpdateText '更新完成，正在重启界面' '#FF22C55E'; Write-UpdateCache 'latest' ([string]$kv['LATEST'])
            if ($script:checkJob) { Stop-Job $script:checkJob -ErrorAction SilentlyContinue; Remove-Job $script:checkJob -Force -ErrorAction SilentlyContinue; $script:checkJob = $null }
            Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + "$BASE\SwitcherUI.ps1" + '"'); $win.Close()
        } elseif ($kv['STATUS'] -eq 'latest') { $win.FindName('BtnUpdate').IsEnabled = $true; $win.FindName('BtnLater').IsEnabled = $true; $win.FindName('BtnCheckUpdate').IsEnabled = $true; Show-UpdateNote '已是最新版本' $false; Write-UpdateCache 'latest' ([string]$kv['LATEST']) }
        else { Set-UpdateText ("更新失败：" + $(if ($kv['MESSAGE']) { $kv['MESSAGE'] } else { '更新失败，请稍后重试' })) '#FFF87171'; $win.FindName('BtnUpdate').IsEnabled = $true; $win.FindName('BtnLater').IsEnabled = $true; $win.FindName('BtnCheckUpdate').IsEnabled = $true }
    }); $script:updateTimer.Start()
})
$win.Add_SizeChanged({
    $compact = $win.ActualWidth -lt 960
    $tiny = $win.ActualWidth -lt 720
    $sidebarWidth = if ($tiny) { 0 } elseif ($compact) { 78 } else { 224 }
    $win.FindName('MainLayout').ColumnDefinitions[0].Width = [Windows.GridLength]::new($sidebarWidth)
    $win.FindName('Sidebar').Visibility = $(if ($tiny) { 'Collapsed' } else { 'Visible' })
    foreach ($name in @('BrandDescription','GuardCard')) {
        $win.FindName($name).Visibility = $(if ($compact) { 'Collapsed' } else { 'Visible' })
    }
    foreach ($pair in @(@('ActiveNavLabel','ActiveNavCompactLabel'), @('NavToolsLabel','NavToolsCompactLabel'), @('NavSettingsLabel','NavSettingsCompactLabel'))) {
        $win.FindName($pair[0]).Visibility = $(if ($compact) { 'Collapsed' } else { 'Visible' })
        $win.FindName($pair[1]).Visibility = $(if ($compact) { 'Visible' } else { 'Collapsed' })
    }
    $header = $win.FindName('HeaderGrid')
    $headerColumns = if ($tiny) { 1 } else { 2 }
    if ($header.ColumnDefinitions.Count -ne $headerColumns) {
        $header.ColumnDefinitions.Clear(); $header.RowDefinitions.Clear()
        $widths = if ($tiny) { @('*') } else { @('*','Auto') }
        foreach ($width in $widths) {
            $definition = New-Object System.Windows.Controls.ColumnDefinition
            $definition.Width = (New-Object System.Windows.GridLengthConverter).ConvertFromString($width)
            [void]$header.ColumnDefinitions.Add($definition)
        }
        for ($i = 0; $i -lt $headerColumns; $i++) { [void]$header.RowDefinitions.Add((New-Object System.Windows.Controls.RowDefinition)) }
    }
    $actions = $win.FindName('HeaderActions')
    [Windows.Controls.Grid]::SetColumn($actions, $(if ($tiny) { 0 } else { 1 }))
    [Windows.Controls.Grid]::SetRow($actions, $(if ($tiny) { 1 } else { 0 }))
    $actions.Margin = [Windows.Thickness]::new(0, $(if ($tiny) { 16 } else { 0 }), 0, 0)
    foreach ($pair in @(@('HeroGrid','ProxyCard'), @('BottomGrid','BottomSidePanel'))) {
        $grid = $win.FindName($pair[0]); $second = $win.FindName($pair[1])
        $desired = if ($compact) { 1 } else { 3 }
        if ($grid.ColumnDefinitions.Count -ne $desired) {
            $grid.ColumnDefinitions.Clear(); $grid.RowDefinitions.Clear()
            $widths = if ($compact) { @('*') } else { @('3*','16','2*') }
            foreach ($width in $widths) {
                $definition = New-Object System.Windows.Controls.ColumnDefinition
                $definition.Width = (New-Object System.Windows.GridLengthConverter).ConvertFromString($width)
                [void]$grid.ColumnDefinitions.Add($definition)
            }
            if ($compact) { for ($i = 0; $i -lt 2; $i++) { [void]$grid.RowDefinitions.Add((New-Object System.Windows.Controls.RowDefinition)) } }
        }
        [Windows.Controls.Grid]::SetColumn($second, $(if ($compact) { 0 } else { 2 }))
        [Windows.Controls.Grid]::SetRow($second, $(if ($compact) { 1 } else { 0 }))
        $second.Margin = [Windows.Thickness]::new(0, $(if ($compact) { 16 } else { 0 }), 0, 0)
    }
    $accountGrid = $win.FindName('AccountGrid')
    $columns = if ($compact) { 2 } else { 4 }
    if ($accountGrid.ColumnDefinitions.Count -eq $columns) { return }
    $accountGrid.ColumnDefinitions.Clear()
    $accountGrid.RowDefinitions.Clear()
    for ($i = 0; $i -lt $columns; $i++) { [void]$accountGrid.ColumnDefinitions.Add((New-Object System.Windows.Controls.ColumnDefinition)) }
    for ($i = 0; $i -lt [Math]::Ceiling(4 / $columns); $i++) { [void]$accountGrid.RowDefinitions.Add((New-Object System.Windows.Controls.RowDefinition)) }
    foreach ($slot in @('A','B','C','D')) {
        $index = [Array]::IndexOf(@('A','B','C','D'), $slot)
        [Windows.Controls.Grid]::SetColumn($win.FindName("Btn$slot"), ($index % $columns))
        [Windows.Controls.Grid]::SetRow($win.FindName("Btn$slot"), [Math]::Floor($index / $columns))
    }
})
$win.Add_ContentRendered({ Start-UpdateCheck $false; Refresh-Checks })
$win.Add_Closing({ if ($script:isBusy -or $script:updateRunning) { $_.Cancel = $true; Set-Banner '正在执行写入或切换操作，请等待完成后再关闭' 'warn' } })
$win.Add_Closed({ foreach ($timer in @($script:uiTimer,$script:checkTimer,$script:updateTimer)) { if ($timer) { $timer.Stop() } }; foreach ($job in @($script:uiJob,$script:checkJob,$script:updateJob)) { if ($job) { Stop-Job $job -ErrorAction SilentlyContinue; Remove-Job $job -Force -ErrorAction SilentlyContinue } } })
[void]$win.ShowDialog()
