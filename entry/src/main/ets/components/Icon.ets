/**
 * 用画布绘制的线性图标，对应原型中的 SVG 路径（24 x 24 坐标系）。
 */
@Component
export struct Icon {
  /** power / globe / sliders / arrow / logo / bolt */
  @Prop kind: string;
  @Prop color: string;
  @Prop iconSize: number;

  private settings: RenderingContextSettings = new RenderingContextSettings(true);
  private ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);

  build() {
    Canvas(this.ctx)
      .width(this.iconSize)
      .height(this.iconSize)
      .onReady(() => {
        this.draw();
      })
  }

  private draw(): void {
    const s = this.iconSize / 24;
    const c = this.ctx;
    c.lineCap = 'round';
    c.lineJoin = 'round';
    c.lineWidth = 1.8 * s;
    c.strokeStyle = this.color;
    c.fillStyle = this.color;
    c.beginPath();
    if (this.kind === 'power') {
      c.moveTo(12 * s, 3 * s);
      c.lineTo(12 * s, 12 * s);
      c.moveTo(6 * s, 6 * s);
      // 逆时针画 270 度，缺口留在正上方。
      c.arc(12 * s, 12 * s, 9 * s, 3.927, -0.785, true);
      c.stroke();
    } else if (this.kind === 'globe') {
      c.arc(12 * s, 12 * s, 9 * s, 0, 6.283);
      c.moveTo(3 * s, 12 * s);
      c.lineTo(21 * s, 12 * s);
      c.stroke();
      c.beginPath();
      c.ellipse(12 * s, 12 * s, 4.5 * s, 9 * s, 0, 0, 6.283);
      c.stroke();
    } else if (this.kind === 'sliders') {
      c.moveTo(3 * s, 7 * s);
      c.lineTo(5.5 * s, 7 * s);
      c.moveTo(14.5 * s, 7 * s);
      c.lineTo(21 * s, 7 * s);
      c.moveTo(3 * s, 17 * s);
      c.lineTo(10.5 * s, 17 * s);
      c.moveTo(19.5 * s, 17 * s);
      c.lineTo(21 * s, 17 * s);
      c.moveTo(14.5 * s, 7 * s);
      c.arc(10 * s, 7 * s, 4.5 * s, 0, 6.283);
      c.moveTo(19.5 * s, 17 * s);
      c.arc(15 * s, 17 * s, 4.5 * s, 0, 6.283);
      c.stroke();
    } else if (this.kind === 'arrow') {
      c.moveTo(9 * s, 5 * s);
      c.lineTo(16 * s, 12 * s);
      c.lineTo(9 * s, 19 * s);
      c.stroke();
    } else if (this.kind === 'logo') {
      c.moveTo(2 * s, 10 * s);
      c.quadraticCurveTo(7 * s, 2 * s, 12 * s, 10 * s);
      c.quadraticCurveTo(17 * s, 18 * s, 22 * s, 10 * s);
      c.moveTo(2 * s, 16 * s);
      c.quadraticCurveTo(7 * s, 8 * s, 12 * s, 16 * s);
      c.quadraticCurveTo(17 * s, 24 * s, 22 * s, 16 * s);
      c.stroke();
    } else {
      // 闪电
      c.moveTo(13 * s, 2 * s);
      c.lineTo(4 * s, 14 * s);
      c.lineTo(11 * s, 14 * s);
      c.lineTo(10 * s, 22 * s);
      c.lineTo(20 * s, 9 * s);
      c.lineTo(12 * s, 9 * s);
      c.closePath();
      c.stroke();
    }
  }
}
