import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';

const DOMAIN = 0x0000;
const TAG = 'ClashEntry';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onCreate');
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'Failed to load the content. Cause: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, TAG, 'Succeeded in loading the content.');
      // 沉浸式：界面铺满整块屏幕（包括状态栏和底部手势区域），
      // 页面自己读取安全区高度，把内容让开这两块区域。
      const windowClass = windowStage.getMainWindowSync();
      windowClass.setWindowBackgroundColor('#0c1928');
      windowClass.setWindowSystemBarProperties({
        statusBarContentColor: '#ffffff',
        navigationBarContentColor: '#ffffff'
      }).catch((err: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'set system bar failed: %{public}s', JSON.stringify(err));
      });
      windowClass.setWindowLayoutFullScreen(true).then(() => {
        this.applyInsets(windowClass);
      }).catch((err: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'set full screen failed: %{public}s', JSON.stringify(err));
        this.applyInsets(windowClass);
      });
      // 横竖屏切换、折叠屏开合时安全区会变化。
      windowClass.on('avoidAreaChange', () => {
        this.applyInsets(windowClass);
      });
    });
  }

  // 把状态栏和底部手势区域的高度（换算成 vp）交给页面使用。
  private applyInsets(windowClass: window.Window): void {
    try {
      const system = windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const indicator = windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const top = system.topRect.height;
      const bottom = Math.max(system.bottomRect.height, indicator.bottomRect.height);
      AppStorage.setOrCreate('topInset', px2vp(top));
      AppStorage.setOrCreate('bottomInset', px2vp(bottom));
      hilog.info(DOMAIN, TAG, 'insets: top %{public}d, bottom %{public}d px', top, bottom);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'read avoid area failed: %{public}s', JSON.stringify(err));
      AppStorage.setOrCreate('topInset', 0);
      AppStorage.setOrCreate('bottomInset', 0);
    }
  }

  onWindowStageDestroy(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onForeground');
  }

  onBackground(): void {
    hilog.info(DOMAIN, TAG, '%{public}s', 'Ability onBackground');
  }
}
