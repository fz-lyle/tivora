/** 从屏幕底部弹出的面板，用于确认操作和说明文字。 */
@Component
export struct SheetPanel {
  /** 底部安全区高度，面板底边要让它开。 */
  @StorageLink('bottomInset') bottomInset: number = 0;
  @Prop title: string;
  @Prop description: string;
  /** 主按钮文字，为空时不显示 */
  @Prop primaryLabel: string;
  /** 次按钮文字，为空时不显示 */
  @Prop cancelLabel: string;
  onPrimary: () => void = () => {
  };
  onCancel: () => void = () => {
  };
  /** 说明文字下方的自定义内容。 */
  @BuilderParam content: () => void = this.emptyContent;

  @Builder
  emptyContent() {
  }

  build() {
    Column() {
      Text(this.title)
        .fontSize(21)
        .fontColor('#f6fbff')
        .width('100%')
        .margin({ bottom: 6 })
      if (this.description) {
        Text(this.description)
          .fontSize(14)
          .fontColor('#c6d3df')
          .lineHeight(24)
          .width('100%')
          .margin({ bottom: 14 })
      }
      this.content()
      if (this.primaryLabel) {
        Button(this.primaryLabel)
          .width('100%')
          .height(52)
          .backgroundColor('#91f3de')
          .fontColor('#0d3241')
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .borderRadius(14)
          .margin({ bottom: 7 })
          .onClick(() => {
            this.onPrimary();
          })
      }
      if (this.cancelLabel) {
        Button(this.cancelLabel)
          .width('100%')
          .height(52)
          .backgroundColor('#243a50')
          .fontColor('#f6fbff')
          .fontSize(15)
          .borderRadius(14)
          .onClick(() => {
            this.onCancel();
          })
      }
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding({ left: 22, right: 22, top: 26, bottom: 20 + this.bottomInset })
    .backgroundColor('#192c40')
    .borderRadius({ topLeft: 28, topRight: 28 })
    // 出现时从底部滑入并渐显，消失时向下滑出并渐隐。
    .transition(TransitionEffect.asymmetric(
      TransitionEffect.translate({ y: 320 }).combine(TransitionEffect.OPACITY)
        .animation({ duration: 300, curve: Curve.EaseOut }),
      TransitionEffect.translate({ y: 120 }).combine(TransitionEffect.OPACITY)
        .animation({ duration: 200, curve: Curve.EaseIn })
    ))
  }
}
