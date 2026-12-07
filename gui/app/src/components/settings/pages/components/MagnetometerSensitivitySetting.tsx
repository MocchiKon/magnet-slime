import { useEffect, useMemo } from 'react';
import { useForm } from 'react-hook-form';
import { SettingDef } from '@/components/settings/settings-definitions';
import { SettingRow } from '@/components/settings/SettingRow';
import { settingReset } from '@/components/settings/SettingReset';
import { NumberSelector } from '@/components/commons/NumberSelector';
import { useLocaleConfig } from '@/i18n/config';
import {
  sendMagnetometerCommand,
  useMagnetometerGlobal,
} from '@/hooks/magnetometer';

type SensitivityForm = {
  sensitivity: number;
};

/** Default when the server has not said (it sends its own in the channel's hello). */
const DEFAULT_SENSITIVITY = 0.5;

/**
 * Anti-disturbance sensitivity of the server-side magnetometer fusion. Not in SolarXR: read and
 * written through the magnetometer channel, so it needs the magnet-slime server.
 */
export function MagnetometerSensitivitySetting({
  setting,
}: {
  setting: SettingDef;
}) {
  const { connected, sensitivity, hello } = useMagnetometerGlobal();
  const { currentLocales } = useLocaleConfig();
  const defaultValue = hello?.defaultSensitivity ?? DEFAULT_SENSITIVITY;

  const percentFormat = useMemo(
    () =>
      new Intl.NumberFormat(currentLocales, {
        style: 'percent',
        maximumFractionDigits: 0,
      }),
    [currentLocales]
  );

  const { control, watch, handleSubmit, reset, setValue } =
    useForm<SensitivityForm>({
      defaultValues: { sensitivity: sensitivity ?? defaultValue },
    });

  const onSubmit = (values: SensitivityForm) => {
    sendMagnetometerCommand({
      type: 'set-sensitivity',
      value: values.sensitivity,
    });
  };

  useEffect(() => {
    const subscription = watch((_, { type }) => {
      if (type === 'change') handleSubmit(onSubmit)();
    });
    return () => subscription.unsubscribe();
  }, []);

  useEffect(() => {
    if (sensitivity !== null) reset({ sensitivity });
  }, [sensitivity]);

  const resetSensitivity = settingReset<SensitivityForm, 'sensitivity'>(
    defaultValue,
    watch('sensitivity'),
    (next) => {
      setValue('sensitivity', next);
      handleSubmit(onSubmit)();
    }
  );

  const available = connected && sensitivity !== null;

  return (
    <SettingRow
      setting={setting}
      controlWidth="wide"
      disabled={!available}
      disabledReason="settings-general-tracker_mechanics-mag_sensitivity-unavailable"
      {...resetSensitivity}
      control={
        <NumberSelector
          control={control}
          name="sensitivity"
          valueLabelFormat={(value) => percentFormat.format(value)}
          min={0}
          max={1}
          step={0.05}
          disabled={!available}
        />
      }
    />
  );
}
