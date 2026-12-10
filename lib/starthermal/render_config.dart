import '../render/render_params.dart';

/// Apply StarThermal's display processing while retaining the shared live
/// thermal colormap selected in the main projection controls.
RenderParams starThermalProjectionParams(RenderParams current) =>
    current.copyWith(
      bilateralEnabled: false,
      stripeSuppressionEnabled: true,
      useCustomColors: false,
      upsampleScale: 2,
      thermalView: const ThermalViewParams(),
    );
