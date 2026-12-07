function [Pout_W, Ploss_W, outsideFit] = MultiPlus_model(Pin_W, model, mode)
% MultiPlus inverter/charger conversion model
% Purpose      Map signed aggregate three-phase AC power to effective bus DC
%              power, or recover the AC power required for a given DC power.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (revision)
%
% Run          [Pdc,L,flag] = MultiPlus_model(Pac,model,"ac_to_dc") (default).
%              [Pac,L,flag] = MultiPlus_model(Pdc,model,"dc_to_ac").
% Input        Power in W and SelectedModel from MultiPlus_model_parameters.mat.
%              Identification also uses the internal "basis" mode.
% Output       Converted power and loss in W, with the input shape. The flag
%              marks a finite result outside its branch's training range.
% Conventions  Positive AC means absorption, positive DC means bus delivery.
%              L = Pac - Pdc. The fitted effective loss includes the assumed
%              standby of the three units and external DC auxiliary loads.
% Quality      The inverse uses the monotone forward map. The model describes
%              energised operation. Battery internal losses are accounted for
%              separately. Nonfinite inputs return NaN power and loss.
% AI support   AI tools assisted with documentation of the model interface.
    if nargin < 3, mode = "ac_to_dc"; end
    mode = string(mode);
    validateattributes(Pin_W,{'numeric'},{'real'});
    if mode == "basis"
        Pout_W = basis(double(Pin_W(:)),model);
        Ploss_W = [];
        outsideFit = [];
        return
    end

    inputSize = size(Pin_W);
    power_W = double(Pin_W(:));
    valid = isfinite(power_W);
    power_W(~valid) = 0; % Restore NaNs after evaluating finite working values.

    switch mode
        case "ac_to_dc"
            ac_W = power_W;
            loss_W = loss(ac_W,model);
            output_W = ac_W-loss_W;
        case "dc_to_ac"
            % At zero AC, DC equals minus the idle loss. The fitted forward
            % slope is at least 0.5, so this bracket contains the inverse.
            idle_W = model.Coefficients(1)*model.StandbyScale_W;
            radius_W = 2*(abs(power_W)+idle_W+1);
            lower_W = -radius_W;
            upper_W = radius_W;
            for k = 1:40
                mid_W = (lower_W+upper_W)/2;
                below = mid_W-loss(mid_W,model) < power_W;
                lower_W(below) = mid_W(below);
                upper_W(~below) = mid_W(~below);
            end
            ac_W = (lower_W+upper_W)/2;
            loss_W = loss(ac_W,model);
            output_W = ac_W;
        otherwise
            error('Mode must be ac_to_dc or dc_to_ac.');
    end

    outsideFit = valid & ((ac_W >= 0 & ac_W > model.PfitMaxCharge_W) | ...
                          (ac_W < 0 & -ac_W > model.PfitMaxDischarge_W));
    output_W(~valid) = NaN;
    loss_W(~valid) = NaN;
    Pout_W = reshape(output_W,inputSize);
    Ploss_W = reshape(loss_W,inputSize);
    outsideFit = reshape(outsideFit,inputSize);
end

function loss_W = loss(ac_W,model)
    loss_W = basis(ac_W,model)*model.Coefficients(:);
end

function design = basis(ac_W,model)
    [charging,chargeIdleWeight] = branch(max(ac_W,0),model.ChargeType, ...
        model.ChargeBreak_W,model.PfitMaxCharge_W,true);
    [discharging,~] = branch(max(-ac_W,0),model.DischargeType, ...
        model.DischargeBreak_W,model.PfitMaxDischarge_W,false);
    if string(model.ChargeType) == "constant" && string(model.DischargeType) == "constant"
        idleWeight = zeros(size(ac_W)); % Legacy constant-efficiency model.
    else
        idleWeight = ones(size(ac_W));
        idleWeight(ac_W>=0) = chargeIdleWeight(ac_W>=0);
    end
    design = [model.StandbyScale_W*idleWeight,0.5*charging,0.5*discharging];
end

function [design,idleWeight] = branch(magnitude_W,kind,break_W,fitMax_W,isCharging)
    % Both curved branches continue linearly beyond their training range.
    idleWeight = ones(size(magnitude_W));
    switch string(kind)
        case {"constant","affine"}
            design = magnitude_W;
        case "quadratic"
            within_W = min(magnitude_W,fitMax_W);
            weight_W = within_W.^2/(2*fitMax_W);
            design = [within_W-weight_W,weight_W+max(magnitude_W-fitMax_W,0)];
        case "piecewise"
            aboveBreak_W = max(magnitude_W-break_W,0);
            span_W = fitMax_W-break_W;
            within_W = min(aboveBreak_W,span_W);
            weight_W = within_W.^2/(2*span_W);
            design = [min(magnitude_W,break_W),within_W-weight_W, ...
                weight_W+max(aboveBreak_W-span_W,0)];
            if isCharging
                % Identification bounds the first slope to retain the idle floor.
                idleWeight = max(1-magnitude_W/break_W,0);
            end
        otherwise
            error('Unknown branch type.');
    end
end
