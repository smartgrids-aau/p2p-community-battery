function [Pout_W, Ploss_W, outsideFit] = ChargeController_model(Pin_W, model)
% Charge-controller conversion from PV input to DC-bus output
% Purpose      Estimate aggregate controller output and conversion loss from
%              PV input power using the coefficients identified for this site.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (revision)
%
% Run          Call [Pout_W, Ploss_W, outsideFit] = ChargeController_model(Pin_W, model).
%              Keep this function in ChargeController_Modelling.
% Input        Pin_W is PV input power in W. Pass SelectedModel from
%              charge_controller_results/ChargeController_model_parameters.mat.
% Output       DC output and loss in W, plus a logical upper-range flag.
%              Each output has the dimensions of Pin_W.
% Conventions  Positive power flows from the PV array to the DC bus. For an
%              interval of dt hours, mean input in W = 1000 * input kWh / dt.
% Quality      Invalid or negative inputs give NaN power and loss. Inputs
%              above the fitted maximum retain a prediction and a review flag.
%              The model covers conversion only. Curtailment, voltage limits
%              and night-time consumption lie outside its scope.
% AI support   AI tools assisted with restructuring and documenting the model.

    validateattributes(Pin_W, {'numeric'}, {'real'});
    input_W = double(Pin_W);
    valid = isfinite(input_W) & input_W >= 0;
    outsideFit = valid & input_W > model.PfitMax_W;
    input_W(~valid) = 0;  % Use finite working values until the result is masked.
    slopes = model.Coefficients(:);

    switch string(model.Type)
        case {"linear","constant"}
            % A constant fraction of input power is lost at every operating point.
            loss_W = slopes(1) * input_W;
        case "quadratic"
            % The slope of the loss curve changes linearly up to the fitted
            % maximum. Above it the curve continues with its terminal slope.
            inRange_W = min(input_W, model.PfitMax_W);
            weight_W = inRange_W.^2 / (2 * model.PfitMax_W);
            excess_W = max(input_W - model.PfitMax_W, 0);
            loss_W = slopes(1) * (inRange_W - weight_W) + slopes(2) * (weight_W + excess_W);
        case "piecewise"
            % Both segments meet at Break_W. The second slope applies only
            % to the share of input power above this point.
            loss_W = slopes(1) * min(input_W, model.Break_W) ...
                   + slopes(2) * max(input_W - model.Break_W, 0);
        otherwise
            error('Unknown charge-controller model type: %s', string(model.Type));
    end

    % The active fixed term is funded by PV input. Older parameter files
    % contain only slopes and use the original zero-intercept relationship.
    if isfield(model,'FixedLoss_W'), loss_W = loss_W + model.FixedLoss_W; end
    Ploss_W = min(max(loss_W, 0), input_W);
    Pout_W = input_W - Ploss_W;
    Ploss_W(~valid) = NaN;
    Pout_W(~valid) = NaN;
end
